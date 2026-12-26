module CrystalClick
  # Verified TLS profiles for a ClickHouse Cloud service or private DNS alias.
  # Supply a service hostname without a scheme, credentials, path or port.
  # Use secrets from an authorized source. System CA roots are used by default.
  #
  # ```
  # service = CrystalClick::Cloud.new(host: ENV["CLICKHOUSE_HOST"],
  #   user: ENV["CLICKHOUSE_USER"], password: ENV["CLICKHOUSE_PASSWORD"])
  # service.native(pool_size: 4) do |db|
  #   puts db.scalar("SELECT toUInt64(1)", as: UInt64)
  # end
  # service.https.query("SELECT version()") { |batch| p batch.row_count }
  # ```
  #
  # Both transports verify the hostname and issuer. Native attempts refer to
  # the service endpoint, which may route to different physical nodes. The
  # node-local Inspector is therefore unavailable. No plaintext fallback,
  # discovery, service provisioning or automatic query replay is performed.
  class Cloud
    # Builds a lazy profile. Port overrides allow private TLS listeners.
    # A shared `Telemetry` remains owned by its caller.
    def initialize(*, @host : String, @user : String = "default", @password : String = "",
                   @database : String = "default", @ca_file : String? = nil,
                   @native_port : Int32 = 9440, @https_port : Int32 = 8443,
                   @telemetry : Telemetry? = nil)
      labels = @host.split('.')
      unless @host.bytesize <= 253 && !@host.matches?(/\A[0-9.]+\z/) &&
             labels.all? { |s| s.matches?(/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/) }
        raise ArgumentError.new("expected a service DNS hostname")
      end
      Endpoint.new(@host, @native_port)
      Endpoint.new(@host, @https_port)
      if @user.empty? || {@user, @password}.any? { |s| s.matches?(/[\x00-\x1f\x7f]/) }
        raise ArgumentError.new("invalid Cloud credentials")
      end
    end

    # Creates a bounded TLS client. Close it when finished. Extra options
    # configure budgets and timeouts, never the destination or TLS policy.
    def native(*, pool_size : Int32 = 1, max_waiters : Int32 = 128, checkout_timeout : Time::Span? = nil,
               connect_timeout : Time::Span = 5.seconds, io_timeout : Time::Span = 30.seconds,
               query_timeout : Time::Span = 60.seconds, cleanup_timeout : Time::Span = 2.seconds,
               limits : Native::Limits = Native::Limits.new) : Client
      Client.new(host: @host, port: @native_port, user: @user, password: @password, database: @database,
        tls: true, ca_file: @ca_file, proxied: true, telemetry: @telemetry, pool_size: pool_size,
        max_waiters: max_waiters, checkout_timeout: checkout_timeout, connect_timeout: connect_timeout,
        io_timeout: io_timeout, query_timeout: query_timeout, cleanup_timeout: cleanup_timeout, limits: limits)
    end

    # Opens a scoped Native client. Always closes its pool on block exit.
    def native(**options, &)
      client = native(**options)
      begin
        yield client
      ensure
        client.close
      end
    end

    # Creates a verified HTTPS client. Every bounded exchange uses its own
    # socket, so callers do not need to drain or close a shared HTTP pool.
    def https(*, max_response_bytes : Int64 = 64_i64 * 1024 * 1024, max_blocks : Int32 = 4096,
              connect_timeout : Time::Span = 5.seconds, io_timeout : Time::Span = 30.seconds,
              query_timeout : Time::Span = 60.seconds, limits : Native::Limits = Native::Limits.new) : HTTPClient
      HTTPClient.new(host: @host, port: @https_port, user: @user, password: @password, database: @database,
        tls: true, ca_file: @ca_file, telemetry: @telemetry, max_response_bytes: max_response_bytes,
        max_blocks: max_blocks, connect_timeout: connect_timeout, io_timeout: io_timeout,
        query_timeout: query_timeout, limits: limits)
    end

    # Omits hostname, account and credentials from diagnostic output.
    def inspect(io : IO) : Nil
      io << "CrystalClick::Cloud(tls=true)"
    end
  end
end
