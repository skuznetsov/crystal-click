# Opt-in, read-only transport check. Run only against a service you are
# authorized to query. No discovery, DDL, INSERT, inspection or retries.
require "../src/crystal-click/client"

begin
  profile = CrystalClick::Cloud.new(host: ENV["CLICKHOUSE_HOST"], user: ENV["CLICKHOUSE_USER"],
    password: ENV["CLICKHOUSE_PASSWORD"], database: ENV.fetch("CLICKHOUSE_DATABASE", "default"),
    ca_file: ENV["CLICKHOUSE_CA_FILE"]?, native_port: ENV.fetch("CLICKHOUSE_NATIVE_PORT", "9440").to_i,
    https_port: ENV.fetch("CLICKHOUSE_HTTPS_PORT", "8443").to_i)
  sql = "SELECT toUInt64(42) AS answer"
  profile.native(query_timeout: 15.seconds) do |db|
    raise "unexpected Native result" unless db.scalar(sql, as: UInt64) == 42
  end
  values = [] of UInt64
  profile.https(query_timeout: 15.seconds).query(sql) do |batch|
    batch.row_count.times { |row| values << batch[0][row].as(UInt64) }
  end
  raise "unexpected HTTPS result" unless values == [42_u64]
  puts "PASS verified Native TLS and HTTPS SELECT"
rescue ex
  # Connection exceptions can contain credentials, DNS or server details.
  STDERR.puts "Cloud transport check failed (#{ex.class}). Verify the service settings and permissions."
  exit 1
end
