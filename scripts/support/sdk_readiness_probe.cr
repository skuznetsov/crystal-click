# Regression controls for the original S1–S7 audit. Run separately from
# coverage so these controls cannot mask missing SDK test entries.
require "../../src/crystal-click/client"

include CrystalClick

private def acknowledgement(scenario : Symbol) : InsertReceipt
  server = TCPServer.new("127.0.0.1", 0)
  finished = Channel(Exception?).new(1)
  spawn do
    begin
      server.accept do |socket|
        socket.read_timeout = 3.seconds
        request = HTTP::Request.from_io(socket).as(HTTP::Request)
        request.body.not_nil!.gets_to_end
        id = request.query_params["query_id"]
        error = "X-ClickHouse-Exception-Code: 60\r\n"
        socket << "HTTP/1.1 200 OK\r\nX-ClickHouse-Query-Id: #{id}\r\n"
        socket << error if scenario == :header
        socket << "Trailer: X-ClickHouse-Exception-Code\r\n" if scenario == :trailer
        socket << "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n"
        socket << error if scenario == :trailer
        socket << "\r\n"
        socket.flush
      end
      finished.send(nil)
    rescue ex
      finished.send(ex)
    end
  end
  http = HTTPClient.new(host: "127.0.0.1", port: server.local_address.port, query_timeout: 5.seconds)
  result = http.insert("events", Batch.from_rows([{id: 1_u64}]), ack: :sync)
  select
  when error = finished.receive
    raise error if error
  when timeout(5.seconds)
    raise "HTTP peer did not finish"
  end
  result
ensure
  server.try &.close
end

clean = acknowledgement(:clean)
header = acknowledgement(:header)
raise "invalid HTTP controls" unless clean.confirmed? && header.unknown?
trailer = acknowledgement(:trailer)
error = trailer.error.as(HTTPError)
raise "late error confirmed" unless trailer.unknown? && error.dispatched &&
                                    error.server_code == 60 && error.query_id == trailer.query_id
puts "HTTP insert clean=#{clean.status} header=#{header.status} trailer=#{trailer.status}"

start = HistoryEvent.new("node", "QueryStart", 12_i64, 20_i64, 0_u64, 0_u64, 0_u64,
  0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0, [] of Tuple(String, UInt64))
finish = start.copy_with(event: "QueryFinish", event_us: 25_i64)
early = finish.copy_with(event_us: 15_i64)
before = start.copy_with(event: "ExceptionBeforeStart", event_us: 13_i64)
raise "invalid history controls" unless HistoryEvent.classify([finish, start]).present? &&
                                        HistoryEvent.classify([finish, finish]).ambiguous?
raise "conflicting events attributed" unless HistoryEvent.classify([early, start]).ambiguous? &&
                                             HistoryEvent.classify([before, start]).ambiguous?
puts "History finish_before_start=#{HistoryEvent.classify([early, start])} start_and_exception_before_start=#{HistoryEvent.classify([before, start])}"

io = IO::Memory.new
limits = Native::Limits.new(max_block_bytes: 1100_i64)
Native::Writer.new(io, limits).write(Batch.new([Column.string("s", Array.new(1000, ""))]))
io.rewind
decoded = Native::Reader.new(io).read.not_nil!
raise "invalid compact control" unless decoded.row_count == 1000 && io.size == 1012
io.rewind
begin
  Native::Reader.new(io, limits).read
  raise "expanded block admitted"
rescue ex : Native::LimitError
  raise ex unless ex.message.to_s.includes?("expanded")
end
puts "Native encoded=#{io.size} expanded_limit=#{limits.max_expanded_bytes} rejected=true"
