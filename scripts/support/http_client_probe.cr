require "../../src/crystal-click/client"

mode, host, port = ARGV[0], ARGV[1], ARGV[2].to_i
tls = ARGV[3] == "tls"
ca = ARGV[4]? == "-" ? nil : ARGV[4]?
limit = mode.in?("limit", "chunklimit") ? 8_i64 : 1_048_576_i64
blocks = mode == "blocklimit" ? 1 : 4096
timeout = mode == "deadline" ? 200.milliseconds : 5.seconds
delivery = CrystalClick::Telemetry.new
client = CrystalClick::HTTPClient.new(host: host, port: port, telemetry: delivery, tls: tls, ca_file: ca,
  max_response_bytes: limit, max_blocks: blocks, io_timeout: 3.seconds, query_timeout: timeout)
case mode
when "query"
  numbers = [] of UInt64
  result = client.query("SELECT toUInt64(number) AS n FROM numbers(5) ORDER BY n") do |batch|
    batch.row_count.times { |i| numbers << batch[0][i].as(UInt64) }
  end
  raise "wrong rows" unless numbers == [0_u64, 1_u64, 2_u64, 3_u64, 4_u64] && result.rows == 5
  puts "query ok #{result.query_id}"
when "zero"
  count = 0_u64
  result = client.query("SELECT toUInt64(1) AS n WHERE 0") { |batch| count += batch.row_count }
  raise "wrong zero result" unless count == 0 && result.rows == 0
  puts "zero ok"
when "throw"
  calls = 0
  begin
    client.query("SELECT number, throwIf(number >= 65536) AS fail FROM numbers(100000) SETTINGS max_block_size=1024, max_threads=1") { |_| calls += 1 }
    raise "expected real server exception"
  rescue ex : CrystalClick::HTTPError
    raise "exposed a prefix" unless calls.zero?
    raise "wrong server exception #{ex.phase} #{ex.server_code}" unless ex.phase == :server && ex.server_code == 395
    puts "throw rejected #{ex.query_id}"
  end
when "metrics"
  telemetry = CrystalClick::Telemetry.new
  measured = CrystalClick::HTTPClient.new(host: host, port: port, telemetry: telemetry)
  first = measured.query("SELECT toUInt64(1) AS n") { |_| }
  second = measured.query("SELECT toUInt64(1) AS n") { |_| }
  snapshot = telemetry.snapshot
  raise "wrong telemetry" unless snapshot.operations == 2 && snapshot.attempts == 2 && snapshot.rows == 2 && snapshot.bytes > 0
  raise "reused identity" if first.query_id == second.query_id || first.operation_id == second.operation_id
  puts "metrics ok"
when "parameter"
  values = [] of String
  request = CrystalClick::QueryRequest.new("SELECT {v:String} AS s", {v: "a'\tb"})
  client.query(request) { |batch| values << batch[0][0].as(String) }
  raise "wrong parameter" unless values == ["a'\tb"]
  null_seen = false
  client.query(CrystalClick::QueryRequest.new("SELECT {v:Nullable(String)} AS s", {v: nil})) do |batch|
    null_seen = batch[0][0].nil?
  end
  raise "wrong null parameter" unless null_seen
  list_seen = false
  client.query(CrystalClick::QueryRequest.new("SELECT {v:Array(String)} AS s", {v: ["a'b", "c\\d", "e\tf"]})) do |batch|
    list_seen = batch[0][0] == ["a'b", "c\\d", "e\tf"]
  end
  raise "wrong array parameter" unless list_seen
  marker_seen = false
  client.query("SELECT '__exception__' AS s") { |batch| marker_seen = batch[0][0] == "__exception__" }
  raise "incorrect marker handling" unless marker_seen
  error_text_seen = false
  client.query("SELECT 'Code: 395. DB::Exception' AS s") { |batch| error_text_seen = batch[0][0] == "Code: 395. DB::Exception" }
  raise "incorrect error text handling" unless error_text_seen
  binary_seen = false
  client.query("SELECT unhex('FF00FE') AS s") { |batch| binary_seen = batch[0][0].as(String).to_slice == Bytes[255, 0, 254] }
  raise "binary data changed" unless binary_seen
  puts "parameter ok"
when "scriptok", "chunked"
  script_numbers = [] of UInt64
  result = client.query("SELECT toUInt64(1) AS n") { |batch| script_numbers << batch[0][0].as(UInt64) }
  raise "wrong scripted data" unless script_numbers == [1_u64] && result.rows == 1
  puts "#{mode} ok"
when "empty"
  result = client.query("SELECT toUInt64(1) AS n") { |_| raise "unexpected batch" }
  raise "wrong row count" unless result.rows == 0
  puts "empty ok"
when "callback"
  begin
    client.query("SELECT toUInt64(1) AS n") { |_| raise "consumer failure" }
  rescue ex
    raise ex unless ex.message == "consumer failure"
    puts "consumer exception preserved"
  else
    raise "expected consumer exception"
  end
when "insert", "lostinsert", "unframedinsert"
  batch = CrystalClick::Batch.new([CrystalClick::Column.uint64("n", [7_u64, 8_u64])])
  receipt = client.insert("s6_http_test", batch, ack: :sync)
  raise "missing insert identity" unless receipt.query_id
  if mode == "insert"
    raise "insert failed #{receipt.status} #{receipt.error}" unless receipt.confirmed?
  else
    raise "expected unknown" unless receipt.unknown?
  end
  raise "INSERT counted as returned rows" unless delivery.snapshot.rows.zero?
  raise "missing HTTP receipt count" unless delivery.snapshot.insert_count(:http, receipt.status) == 1
  raise "wrong confirmed rows" unless delivery.snapshot.confirmed_insert_rows == (receipt.confirmed? ? 2 : 0)
  puts "insert #{receipt.status} #{receipt.query_id}"
else
  begin
    client.query("SELECT toUInt64(1) AS n") { |_batch| raise "unexpected delivery" }
  rescue ex : CrystalClick::HTTPError
    raise "missing server code" if mode.in?("late", "tagged", "server") && ex.server_code != 395
    raise "wrong deadline" if mode == "deadline" && ex.phase != :deadline
    puts "#{mode} rejected #{ex.phase}"
  else
    raise "expected rejection"
  end
end
