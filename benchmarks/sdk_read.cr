# One isolated, validated read path. Run via scripts/benchmark_sdk_read.py.
require "json"
require "../src/crystal-click/client"

{% if flag?(:sdk_receive_meter) %}
  require "./sdk_receive_meter"
  {% if flag?(:linux) && !flag?(:gc_none) %}
    require "./sdk_gc_meter"
    SDKCollectionMeter.install
  {% end %}
{% end %}

private record ReadRow, id : UInt64, score : UInt64, tag : String

# Keep the same bounded stream while withholding the optional peek window.
private class NoPeekFixture < IO::Sized
  def peek : Bytes?
    nil
  end
end

private class CheckRows
  getter count = 0_u64
  getter first : Time::Span?

  def initialize(@start : Time::Instant, @odd : String)
  end

  def add(id : UInt64, score : UInt64, tag : String) : Nil
    @first ||= @start.elapsed
    unless id == @count && score == id * 3 + 1 && tag == (id.even? ? "even" : @odd)
      raise "value or order changed at row #{@count}"
    end
    @count += 1
  end

  # Keep validation inlined in both binaries. Adding the second byte-view
  # consumer otherwise changes LLVM's decision for the indexed control.
  @[AlwaysInline]
  def add(id : UInt64, score : UInt64, tag : Bytes) : Nil
    @first ||= @start.elapsed
    expected = id.even? ? "even" : @odd
    unless id == @count && score == id * 3 + 1 && tag == expected.to_slice
      raise "value or order changed at row #{@count}"
    end
    @count += 1
  end

  def batch(batch : CrystalClick::Batch) : Nil
    ids = batch.column(0, UInt64)
    scores = batch.column(1, UInt64)
    tags = batch.column(2, String)
    batch.row_count.times { |i| add(ids[i], scores[i], tags[i]) }
  end

  def batch_views(batch : CrystalClick::Batch) : Nil
    ids = batch.column(0, UInt64)
    scores = batch.column(1, UInt64)
    tags = batch[2]
    batch.row_count.times { |i| add(ids[i], scores[i], tags.string_view(i)) }
  end

  def batch_scan(batch : CrystalClick::Batch) : Nil
    ids = batch.column(0, UInt64)
    scores = batch.column(1, UInt64)
    tags = batch[2]
    if tags.responds_to?(:each_string_view)
      i = 0
      tags.each_string_view do |tag|
        add(ids[i], scores[i], tag)
        i += 1
      end
      raise "wrong slot count" unless i == batch.row_count
    else
      # Keep this harness buildable against older SDKs for indexed controls.
      raise "scan requires Column#each_string_view"
    end
  end
end

mode, port, rows, repeats = ARGV[0], ARGV[1].to_i, ARGV[2].to_i, ARGV[3].to_i
block_size = (ARGV[5]? || "8192").to_i
raise "nonpositive workload" unless rows > 0 && repeats > 0 && block_size > 0
odd = case ARGV[4]? || "fixed"
      when "fixed" then "odd!"
      when "mixed" then "odd-value"
      else              raise "unknown tag profile"
      end
sql = "SELECT number AS id, number * 3 + 1 AS score, CAST(if(number % 2 = 0, 'even', '#{odd}') AS String) AS tag " \
      "FROM numbers(#{rows}) SETTINGS max_threads=1, max_block_size=#{block_size}"

CrystalClick::Client.open(host: "127.0.0.1", port: port) do |client|
  # For decoder-only runs obtain the bytes from the server outside the timed
  # section. This path includes the input buffer in process high-water RSS.
  data = IO::Memory.new
  schema = nil
  if {"native", "native_views", "native_stream", "native_unbuffered", "buffered", "row_binary"}.includes?(mode)
    format = mode == "row_binary" ? CrystalClick::BatchFormat::RowBinary : CrystalClick::BatchFormat::Native
    destination = CrystalClick::IOSink.new(data, format)
    report = CrystalClick::Transfer.run(CrystalClick::QuerySource.new(client, sql), destination)
    raise "fixture failed" unless report.success? && report.accepted_rows == rows
    schema = report.schema.not_nil!
  end
  # The String overload retains the immutable Native payload as its backing.
  # Construct it once, outside the timed section.
  immutable = mode == "buffered" ? data.to_s : nil
  (repeats + 2).times do |i|
    data.rewind
    {% if flag?(:sdk_receive_meter) %}
      CrystalClick::Native::ReceiveSlabs.reset_meter
      {% if flag?(:linux) && !flag?(:gc_none) %}
        before_gc = SDKCollectionMeter.start
      {% end %}
    {% end %}
    before = GC.stats.total_bytes
    cpu = Process.times
    start = Time.instant
    check = CheckRows.new(start, odd)
    full_blocks = tail_rows = 0
    outcome = case mode
              when "columns"
                client.query_columns(sql) { |batch| check.batch(batch) }
              when "views"
                client.query_columns(sql) { |batch| check.batch_views(batch) }
              when "scan"
                client.query_columns(sql) do |batch|
                  # max_block_size is only a ceiling. Ignore schema-only blocks
                  # and allow a partial block only at the end of this workload.
                  unless batch.row_count == 0
                    raise "data after partial scan block" unless tail_rows == 0
                    if batch.row_count == block_size
                      full_blocks += 1
                    else
                      tail_rows = batch.row_count
                    end
                  end
                  check.batch_scan(batch)
                end
              when "rows"
                client.query_rows(sql) do |row|
                  check.add(row[0].as(UInt64), row[1].as(UInt64), row[2].as(String))
                end
              when "records"
                client.query(sql, as: ReadRow) { |record| check.add(record.id, record.score, record.tag) }
              when "native"
                CrystalClick::Native::Reader.new(data).each { |batch| check.batch(batch) }
                nil
              when "native_stream", "native_unbuffered"
                stream = mode == "native_stream" ? IO::Sized.new(data, data.size) : NoPeekFixture.new(data, data.size)
                CrystalClick::Native::Reader.new(stream).each { |batch| check.batch(batch) }
                nil
              when "native_views"
                CrystalClick::Native::Reader.new(data).each { |batch| check.batch_views(batch) }
                nil
              when "buffered"
                CrystalClick::Native::Reader.new(immutable.not_nil!).each { |batch| check.batch_views(batch) }
                nil
              when "row_binary"
                CrystalClick::RowBinary::Reader.new(data, schema.not_nil!, 8192).each { |batch| check.batch(batch) }
                nil
              else
                raise "unknown read path"
              end
    elapsed = start.elapsed
    after = Process.times
    allocated = GC.stats.total_bytes - before
    {% if flag?(:sdk_receive_meter) && flag?(:linux) && !flag?(:gc_none) %}
      collections = SDKCollectionMeter.elapsed(before_gc)
    {% end %}
    raise "short read" unless check.count == rows
    if outcome
      raise "delivery mismatch" unless outcome.succeeded? && outcome.delivered_rows == rows
      raise "unexpected reconnect" if i >= 2 && !outcome.reused?
    end
    next if i < 2
    sample = {elapsed_ms: elapsed.total_milliseconds, first_ms: check.first.not_nil!.total_milliseconds,
              cpu_ms: (after.utime + after.stime - cpu.utime - cpu.stime) * 1000,
              user_ms: (after.utime - cpu.utime) * 1000, system_ms: (after.stime - cpu.stime) * 1000,
              allocated: allocated, rows: check.count, block_size: block_size,
              full_blocks: full_blocks, tail_rows: tail_rows}
    {% if flag?(:sdk_receive_meter) %}
      receive = CrystalClick::Native::ReceiveSlabs.snapshot
      {% if flag?(:linux) && !flag?(:gc_none) %}
        receive = receive.merge(collections)
      {% end %}
      sample = sample.merge(receive: receive)
    {% end %}
    puts sample.to_json
  end
end
