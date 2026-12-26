require "spec"
require "../../src/crystal-click/client"

describe CrystalClick::HTTPClient do
  it "rejects credentials on cleartext and invalid endpoints" do
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(host: "localhost", password: "secret") }
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(host: "localhost/path") }
  end

  it "rejects unbounded response budgets" do
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(max_response_bytes: 0_i64) }
  end

  it "requires verified TLS for Cloud hostnames and rejects invalid credentials" do
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(host: "x.clickhouse.cloud.") }
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(tls: true, user: "bad\r\nheader") }
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(ca_file: "ca.pem") }
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(port: 0) }
    expect_raises(ArgumentError) { CrystalClick::HTTPClient.new(io_timeout: Time::Span.zero) }
  end

  it "omits credentials when inspected" do
    client = CrystalClick::HTTPClient.new(tls: true, user: "private-user", password: "private-password")
    client.inspect.should_not contain("private")
  end

  it "keeps pre-dispatch failures out of attempt spans and omits their query ID" do
    spans = Channel(CrystalClick::Telemetry::Span).new(2)
    telemetry = CrystalClick::Telemetry.new(include_query_ids: true) { |span| spans.send(span) }
    begin
      http = CrystalClick::HTTPClient.new(telemetry: telemetry)
      batch = CrystalClick::Batch.from_rows([{id: 42_u64}])
      receipt = http.insert("invalid name", batch, ack: :sync)
      receipt.not_sent?.should be_true
      receipt.query_id.should be_nil
      select
      when span = spans.receive
        span.query_id.should be_nil
        span.operation_id.should_not be_nil
        span.scope.operation?.should be_true
      when timeout(2.seconds)
        fail "missing operation span"
      end
      telemetry.snapshot.attempts.should eq(0)
    ensure
      telemetry.close
    end
  end

  it "rejects capture before opening a connection" do
    request = CrystalClick::QueryRequest.new("SELECT 1")
    scope = CrystalClick::InspectionScope.new("localhost", 8123, false, "default", "default")
    capture = CrystalClick::Capture.new(scope, nil, CrystalClick::Native::DiagnosticSettings::None,
      {} of Symbol => CrystalClick::DiagnosticStatus)
    expect_raises(ArgumentError, "HTTP capture is unsupported") do
      CrystalClick::HTTPClient.new(port: 1).query(request.with_capture(capture)) { |_| }
    end
  end
end
