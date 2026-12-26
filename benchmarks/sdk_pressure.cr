# Run via scripts/benchmark_sdk_pressure.py against a disposable local server.
require "json"
require "../src/crystal-click/client"

include CrystalClick

private def group_batch(group : Int32, rows : Int32) : Batch
  ids = Array(UInt64).new(rows) { |i| (group * rows + i).to_u64 }
  Batch.new([Column.uint64("id", ids), Column.string("tag", ids.map { |id| "v#{id}" })])
end

port, readers, groups, rows = ARGV.map(&.to_i)
ready = Channel(Nil).new(readers)
release = Channel(Nil).new
sql = "SELECT number AS id, concat('v', toString(number)) AS tag FROM numbers(#{rows}) " \
      "SETTINGS max_threads=1, max_block_size=#{rows}"

Client.open(host: "127.0.0.1", port: port, pool_size: readers) do |db|
  writer = BufferedInserter.new(db, "queued", ack: :sync, max_rows: rows, max_pending_groups: groups)
  begin
    jobs = Array.new(readers) do
      db.start(sql) do |batch|
        raise "unexpected block split" unless batch.row_count == rows
        ready.send(nil)
        release.receive?
        rows.times do |i|
          raise "read changed" unless batch[0][i] == i.to_u64 && batch[1][i] == "v#{i}"
        end
      end
    end
    readers.times do
      select
      when ready.receive
      when timeout(10.seconds) then raise "missing reader at barrier"
      end
    end

    tickets = Array.new(groups) { |i| writer.enqueue(group_batch(i, rows)) }
    started = Time.instant
    until db.pool_stats.waiting == 1
      raise "writer did not queue" if started.elapsed > 5.seconds
      sleep 1.millisecond
    end
    raise "unoccupied lease" unless db.pool_stats.busy == readers && jobs.all?(&.snapshot.consumer_busy?)
    begin
      writer.enqueue(group_batch(groups, 1), timeout: Time::Span.zero)
      raise "extra group admitted"
    rescue BufferedInsertTimeoutError
    end
    drain = writer.close(timeout: Time::Span.zero)
    unless drain.timed_out? && drain.remaining_groups == groups && drain.remaining_batches == groups &&
           drain.remaining_rows == rows * groups && tickets.all?(&.receipt?.nil?)
      raise "wrong admission or early acknowledgement"
    end
    GC.collect
    heap = GC.stats
    start = Time.instant
    release.close
    raise "incomplete drain" if writer.close(timeout: 30.seconds).timed_out?
    receipts = tickets.map(&.await)
    elapsed = start.elapsed
    raise "lost or repeated write" unless receipts.all? { |r| r.confirmed? && r.rows == rows && r.query_id } &&
                                          receipts.map(&.query_id).uniq.size == groups
    jobs.each do |job|
      outcome = job.await
      raise "incomplete read" unless outcome.succeeded? && outcome.delivered_rows == rows
    end
    raise "lease leak" unless db.pool_stats.busy == 0 && db.pool_stats.waiting == 0
    raise "failed successor" unless db.scalar("SELECT toUInt64(7)", as: UInt64) == 7_u64
    puts({readers: readers, groups: groups, rows_per_group: rows,
          heap_used_at_barrier: heap.heap_size - heap.free_bytes, release_to_drain_ms: elapsed.total_milliseconds}.to_json)
  ensure
    release.close
    writer.close
  end
end
