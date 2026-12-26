# Timed SDK workload for scripts/soak_sdk.py. Use only with a disposable
# loopback server and an empty Memory table: soak (id UInt64, tag String).
require "json"
require "../src/crystal-click/client"

private class SoakCheck < Exception
end

# Fixed-size, cumulative millisecond histogram. Percentiles are upper bounds
# rounded up to a millisecond. The last bucket includes longer operations.
private class Latency
  BUCKETS = 10_001
  @buckets = Array(UInt64).new(BUCKETS, 0_u64)
  @count = 0_u64
  @max = 0.0

  def add(duration : Time::Span) : Nil
    ms = duration.total_milliseconds
    index = Math.min(ms.ceil.to_i, BUCKETS - 1)
    @buckets[index] += 1
    @count += 1
    @max = Math.max(@max, ms)
  end

  private def percentile(percent : UInt64) : Float64
    return 0.0 if @count == 0
    target = (@count * percent + 99) // 100
    cumulative = 0_u64
    @buckets.each_with_index do |count, index|
      cumulative += count
      if cumulative >= target
        return index == BUCKETS - 1 ? @max : Math.min(index.to_f64, @max)
      end
    end
    raise "histogram count mismatch"
  end

  def report
    {p95: percentile(95_u64), p99: percentile(99_u64), max: @max}
  end
end

private class Soak
  ROWS = 256
  SQL  = "SELECT number AS id, concat('v', toString(number)) AS tag FROM numbers(256) " \
         "SETTINGS max_threads=1, max_block_size=256"
  CANCEL_SQL = "SELECT sum(number + sleepEachRow(0.04)) AS value FROM numbers(500) " \
               "SETTINGS max_threads=1, max_block_size=1, interactive_delay=100000"

  @started : Time::Instant
  @deadline : Time::Instant
  @done = Channel(Nil).new(7)
  @failure : String? = nil
  @native_queries = 0_u64
  @http_queries = 0_u64
  @insert_batches = 0_u64
  @insert_rows = 0_u64
  @cancellations = 0_u64
  @native_latency = Latency.new
  @http_latency = Latency.new
  @insert_latency = Latency.new
  @cancel_latency = Latency.new

  def initialize(@duration : Int32)
    @started = Time.instant
    @deadline = @started + @duration.seconds
  end

  private def running? : Bool
    @failure.nil? && Time.instant < @deadline
  end

  private def pause(delay : Time::Span) : Nil
    remaining = @deadline - Time.instant
    sleep Math.min(delay, remaining) if remaining > Time::Span.zero && @failure.nil?
  end

  # All workers run as fibers on the default single-threaded Crystal runtime.
  # Counter updates and histogram updates do not yield.
  private def worker(name : String, &block : ->) : Nil
    spawn do
      begin
        block.call
      rescue ex
        detail = ex.is_a?(SoakCheck) ? ex.message : ex.class.name
        @failure ||= "#{name}: #{detail}"
      ensure
        @done.send(nil)
      end
    end
  end

  private def check_batch(batch : CrystalClick::Batch, count : UInt64) : UInt64
    raise SoakCheck.new("unexpected column count") unless batch.column_count == 2
    ids = batch.column(0, UInt64)
    tags = batch.column(1, String)
    batch.row_count.times do |i|
      id = count + i.to_u64
      unless ids[i] == id && tags[i] == "v#{id}"
        raise SoakCheck.new("invalid SELECT values")
      end
    end
    count + batch.row_count.to_u64
  end

  # Keep only the views across all later requests, pool reuse and GC. These
  # values differ from every workload row, so buffer overwrite is observable.
  private def sentinel(db) : Tuple(Bytes, Bytes)
    retained = nil
    outcome = db.query("SELECT toUInt64(72623859790382856) AS id, 'retained-tag' AS tag") do |batch|
      next if batch.row_count == 0
      raise SoakCheck.new("unexpected sentinel rows") if retained || batch.row_count != 1
      retained = {batch[0].values_view, batch[1].string_view(0)}
    end
    if outcome.is_a?(CrystalClick::QueryOutcome) && !outcome.succeeded?
      raise SoakCheck.new("Native sentinel failed")
    end
    captured = retained
    captured || raise SoakCheck.new("missing sentinel")
  end

  private def native(db : CrystalClick::Client) : Nil
    while running?
      started = Time.instant
      count = 0_u64
      outcome = db.query(SQL) { |batch| count = check_batch(batch, count) }
      unless outcome.succeeded? && outcome.delivered_rows == ROWS && count == ROWS
        raise SoakCheck.new("Native SELECT failed (#{outcome.phase}, #{outcome.boundary})")
      end
      @native_latency.add(started.elapsed)
      @native_queries += 1
      pause(100.milliseconds)
    end
  end

  private def http(db : CrystalClick::HTTPClient) : Nil
    while running?
      started = Time.instant
      count = 0_u64
      result = db.query(SQL) { |batch| count = check_batch(batch, count) }
      raise SoakCheck.new("HTTP SELECT row count changed") unless result.rows == ROWS && count == ROWS
      @http_latency.add(started.elapsed)
      @http_queries += 1
      pause(1.second)
    end
  end

  private def insert(db : CrystalClick::Client) : Nil
    while running?
      start_id = @insert_rows
      ids = Array(UInt64).new(ROWS) { |i| start_id + i.to_u64 }
      batch = CrystalClick::Batch.new([
        CrystalClick::Column.uint64("id", ids),
        CrystalClick::Column.string("tag", ids.map { |id| "v#{id}" }),
      ])
      started = Time.instant
      receipt = db.insert("soak", batch, ack: :sync)
      unless receipt.confirmed? && receipt.rows == ROWS && receipt.query_id
        # An uncertain write must never be retried.
        raise SoakCheck.new("INSERT not confirmed (#{receipt.status})")
      end
      @insert_latency.add(started.elapsed)
      @insert_rows += ROWS
      @insert_batches += 1
      pause(1.second)
    end
  end

  private def cancel_and_reuse(db : CrystalClick::Client) : Nil
    while running?
      started = Time.instant
      job = db.start(CANCEL_SQL) do |_batch|
        raise SoakCheck.new("cancelled aggregate delivered rows")
      end
      begin
        snapshot = job.snapshot
        limit = Time.instant + 4.seconds
        until snapshot.terminal? || (snapshot.read_rows || 0_u64) > 0 || Time.instant >= limit
          snapshot = job.next_snapshot(after: snapshot.sequence, wait: 100.milliseconds)
        end
        if snapshot.terminal? || (snapshot.read_rows || 0_u64) == 0
          raise SoakCheck.new("no progress before cancellation")
        end
        job.cancel
        outcome = job.await
        unless outcome.stopped? && outcome.cancel_sent? && outcome.delivered_rows == 0 &&
               (outcome.boundary.end_of_stream? || outcome.boundary.server_exception?)
          raise SoakCheck.new("cancellation did not reach a server boundary")
        end
        unless db.scalar("SELECT toUInt64(7)", as: UInt64) == 7_u64
          raise SoakCheck.new("successor SELECT failed")
        end
        @cancel_latency.add(started.elapsed)
        @cancellations += 1
      ensure
        job.cancel
        job.await
      end
      next_at = Time.instant + 30.seconds
      while running? && Time.instant < next_at
        pause(100.milliseconds)
      end
    end
  end

  private def emit(event : String) : Nil
    payload = {
      event:          event,
      elapsed_s:      @started.elapsed.total_seconds,
      duration_s:     @duration,
      native_queries: @native_queries,
      http_queries:   @http_queries,
      insert_batches: @insert_batches,
      insert_rows:    @insert_rows,
      cancellations:  @cancellations,
      latency_ms:     {
        native: @native_latency.report,
        http:   @http_latency.report,
        insert: @insert_latency.report,
        cancel: @cancel_latency.report,
      },
    }
    puts payload.to_json
    STDOUT.flush
  end

  def run(native_port : Int32, http_port : Int32) : Nil
    CrystalClick::Client.open(host: "127.0.0.1", port: native_port, pool_size: 2,
      query_timeout: 8.seconds, io_timeout: 8.seconds, checkout_timeout: 8.seconds) do |db|
      http_db = CrystalClick::HTTPClient.new(host: "127.0.0.1", port: http_port,
        query_timeout: 8.seconds, io_timeout: 8.seconds)
      sentinels = {sentinel(db), sentinel(http_db)}
      emit("start")
      4.times { worker("native") { native(db) } }
      worker("http") { http(http_db) }
      worker("insert") { insert(db) }
      worker("cancel") { cancel_and_reuse(db) }

      completed = 0
      until completed == 7
        select
        when @done.receive
          completed += 1
        when timeout(5.seconds)
          emit("progress") if @failure.nil?
        end
      end
      raise SoakCheck.new(@failure.not_nil!) if @failure
      stats = db.pool_stats
      raise SoakCheck.new("pool did not drain") unless stats.busy == 0 && stats.waiting == 0
      GC.collect
      sentinels.each do |(id, tag)|
        unless id.read_only? && tag.read_only? && id == Bytes[8, 7, 6, 5, 4, 3, 2, 1] && tag == "retained-tag".to_slice
          raise SoakCheck.new("retained data changed after connection reuse")
        end
      end
      emit("summary")
    end
  end
end

begin
  raise ArgumentError.new("expected NATIVE_PORT HTTP_PORT DURATION_SECONDS") unless ARGV.size == 3
  native_port, http_port, duration = ARGV.map(&.to_i)
  unless (1..65535).includes?(native_port) && (1..65535).includes?(http_port) && duration > 0
    raise ArgumentError.new("invalid ports or duration")
  end
  Soak.new(duration).run(native_port, http_port)
rescue ex
  # Exception messages from the SDK can include server data.
  detail = ex.is_a?(SoakCheck) || ex.is_a?(ArgumentError) ? ex.message : ex.class.name
  STDERR.puts({event: "error", detail: detail}.to_json)
  exit 1
end
