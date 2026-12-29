require "crystal-click"
require "json"
require "file_utils"

# Companion to the native MergeTree probe. Input generation and the
# independent, exact result oracle are outside the publication timer.
module MergeProbe
  extend self

  alias Worker = NamedTuple(idle_scans: Int64, idle_ns: Int64, scans: Int64, first_ns: Int64, last_ns: Int64)

  def now : Int64
    raise "clock_gettime failed" unless LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out t) == 0
    t.tv_sec.to_i64 * 1_000_000_000_i64 + t.tv_nsec.to_i64
  end

  def key(shape, part, row, parts, n) : UInt64
    case shape
    when "disjoint"    then (part * n + row).to_u64
    when "partial"     then (part * (n // 2) + row).to_u64
    when "interleaved" then (row * parts + part).to_u64
    else                    raise "invalid key distribution"
    end
  end

  # The fixture is part-major. Check the length and total budget before
  # allocating each payload, and keep typed input slices outside the timer.
  def load_fixture(parts : Int32, n : Int32) : Array(Tuple(Slice(UInt64), Slice(String)))
    path = ENV["WIDE_MERGE_FIXTURE"]? || raise "WIDE_MERGE_FIXTURE is required"
    total = 0_u64
    File.open(path, "rb") do |io|
      header = Bytes.new(12)
      result = Array(Tuple(Slice(UInt64), Slice(String))).new(parts) do
        keys = Slice(UInt64).new(n)
        values = Slice(String).new(n) do |row|
          io.read_fully(header)
          key = IO::ByteFormat::LittleEndian.decode(UInt64, header)
          size = IO::ByteFormat::LittleEndian.decode(UInt32, header + 8).to_u64
          raise "fixture keys decrease within a part" if row > 0 && key < keys[row - 1]
          raise "fixture payload exceeds 65536 bytes" if size > 65_536
          raise "fixture payload exceeds 64 MiB" if size > 64_u64 * 1024 * 1024 - total
          total += size
          bytes = Bytes.new(size.to_i)
          io.read_fully(bytes)
          keys[row] = key
          String.new(bytes)
        end
        {keys, values}
      end
      raise "trailing fixture bytes" if io.read_byte
      result
    rescue IO::EOFError
      raise "truncated fixture"
    end
  end

  def bytes(paths) : Int64
    paths.sum(0_i64) { |path| Dir.children(path).sum(0_i64) { |f| File.size(File.join(path, f)) } }
  end

  private class Gate
    @ready = Atomic(Int32).new(0)
    @start = Atomic(Int64).new(0_i64)
    @finish = Atomic(Int64).new(0_i64)
    @aborted = Atomic(Bool).new(false)

    def arrive
      @ready.add(1)
    end

    def ready
      @ready.get
    end

    def start
      @start.get
    end

    def start=(value : Int64)
      @start.set(value)
    end

    def finish
      @finish.get
    end

    def finish=(value : Int64)
      @finish.set(value)
    end

    def abort
      @aborted.set(true)
    end

    def aborted?
      @aborted.get
    end
  end

  def worker(table, oracle, gate) : Worker
    table.with_part_paths do |paths|
      CrystalClick::WidePart.open_reusable_numeric(paths.first, "pk") do |reader|
        values = Slice(UInt64).new(oracle.size)
        marks = reader.mark_count
        read = -> {
          reader.read_numeric_mark_range_into("pk", 0, marks, values)
          # Match the native probe's full memcmp on contiguous UInt64 keys.
          # Slice(UInt64)#== uses a scalar loop in this timed region.
          raise "reader observed mismatched keys" unless values.to_unsafe_bytes == oracle.to_unsafe_bytes
        }
        3.times { read.call }
        gate.arrive
        until gate.start != 0
          raise "aborted" if gate.aborted?
          sleep 100.microseconds
        end
        idle_count = 0_i64
        idle_start = now
        loop do
          read.call
          idle_count += 1
          break if now - idle_start >= 20_000_000
        end
        idle_ns = now - idle_start
        gate.arrive
        intervals = [] of Tuple(Int64, Int64)
        loop do
          break if gate.aborted?
          t0 = now
          read.call
          t1 = now
          intervals << {t0, t1}
          break unless gate.finish == 0
        end
        count = first = last = 0_i64
        intervals.each do |t0, t1|
          next unless gate.start <= t0 && t1 <= gate.finish
          first = t0 if count == 0
          last = t1
          count += 1
        end
        {idle_scans: idle_count, idle_ns: idle_ns, scans: count, first_ns: first, last_ns: last}
      end
    end
  end

  def measure(table, names, workers, oracle)
    gate = Gate.new
    reports = Array(Worker?).new(workers, nil)
    errors = Array(Exception?).new(workers, nil)
    threads = [] of Fiber::ExecutionContext::Isolated
    begin
      workers.times do |i|
        threads << Fiber::ExecutionContext::Isolated.new("reader-#{i}") do
          begin
            reports[i] = worker(table, oracle, gate)
          rescue ex
            errors[i] = ex
            gate.abort
          end
        end
      end
      until gate.ready == workers || gate.aborted?
        sleep 100.microseconds
      end
      gate.start = 1_i64
      until gate.ready == 2 * workers || gate.aborted?
        sleep 100.microseconds
      end
      unless gate.aborted?
        gate.start = now
        {% if flag?(:legacy_merge) %}
          raise "legacy requires two parts without a reader lease" unless names.size == 2 && workers == 0
          table.merge_adjacent(names.first, names.last)
        {% else %}
          table.merge_parts(names)
        {% end %}
        gate.finish = now
      end
    ensure
      gate.abort
      threads.each(&.wait)
    end
    errors.each { |e| raise e if e }
    {gate.start, gate.finish, reports.map(&.not_nil!)}
  end

  # Optional consumption probe. Build a separate packed reference from
  # the sorted fixture after validating the retained output row by row.
  # Only the comparison of already packed windows is on this clock.
  {% if flag?(:wide_compare_probe) %}
    {% unless flag?(:wide_string_view) %}
      {% raise "wide_compare_probe requires wide_string_view" %}
    {% end %}

    def compare_strings(retained, fixture, expected)
      index = 0
      references = retained.map do |_, values|
        lengths = Bytes.new(values.size * 8)
        payload = IO::Memory.new
        values.size.times do |i|
          _, p, row = expected[index]
          value = fixture[p.to_i][1][row.to_i]
          IO::ByteFormat::LittleEndian.encode(value.bytesize.to_u64, lengths[i * 8, 8])
          payload.write(value.to_slice)
          index += 1
        end
        mark = CrystalClick::WidePart::PackedStringMark.read(lengths, payload.size) { payload.to_slice }
        CrystalClick::WideStringView.new(mark, 0, values.size)
      end
      raise "incomplete packed reference" unless index == expected.size
      start = now
      retained.each_with_index do |(_, values), i|
        reference = references[i]
        {% if flag?(:wide_batch_compare) %}
          raise "packed String comparison failed" unless values.bytes_equal?(reference)
        {% else %}
          raise "packed String shape mismatch" unless values.size == reference.size
          values.size.times do |row|
            raise "packed String comparison failed" unless values[row] == reference[row]
          end
        {% end %}
      end
      now - start
    end
  {% end %}

  def run(root, shape, parts, n, readers, rounds)
    raise "invalid geometry" unless 2 <= parts <= 16 && 1 <= n <= 1_000_000 && 0 <= readers <= 16 && rounds > 0
    fixture = shape == "fixture" ? load_fixture(parts, n) : nil
    if fixture && (repeat = ENV["WIDE_MERGE_REPEAT"]?)
      copies = repeat.to_i
      raise "invalid fixture repeat" unless 1 <= copies <= 512 && n <= 1_000_000 // copies && parts * n <= 4_000_000 // copies
      if copies > 1
        # Preserve the original part order and ties within each copy. A
        # disjoint key range per copy keeps the same interleaving at scale.
        maximum = fixture.max_of { |keys, _| keys.last }
        raise "fixture key overflow" if maximum > (UInt64::MAX - (copies - 1).to_u64) // copies.to_u64
        stride = maximum + 1
        fixture = fixture.map do |keys, values|
          raise "fixture part exceeds expansion limit" if values.sum(0_i64, &.bytesize.to_i64) > (240_i64 << 20) // copies
          {Slice(UInt64).new(n * copies) { |i| keys[i % n] + (i // n).to_u64 * stride },
           Slice(String).new(n * copies) { |i| values[i % n] }}
        end
        n *= copies
      end
    end
    Dir.mkdir(root)
    expected = [] of Tuple(UInt64, UInt64, UInt64)
    parts.times do |p|
      n.times do |i|
        k = fixture ? fixture[p][0][i] : key(shape, p, i, parts, n)
        expected << {k, p.to_u64, i.to_u64}
      end
    end
    expected.sort!
    oracle = fixture ? fixture[0][0] : Slice(UInt64).new(n) { |i| key(shape, 0, i, parts, n) }
    rounds.times do |r|
      path = File.join(root, "table-#{r}")
      table = CrystalClick::EmbeddedMergeTreeTable.create(path, "pk", "v")
      insert_ns = 0_i64
      names = Array(String).new(parts) do |p|
        keys, vals = if fixture
                       fixture[p]
                     else
                       {Slice(UInt64).new(n) { |i| key(shape, p, i, parts, n) },
                        Slice(String).new(n) { |i| String.new(Slice[p.to_u64, i.to_u64].to_unsafe_bytes) }}
                     end
        started = now
        name = table.insert(keys, vals, rows_per_mark: 8192)
        insert_ns += now - started
        name
      end
      inputs = table.part_paths
      raise "wrong input count" unless inputs.size == parts
      input_bytes = bytes(inputs)
      t0, t1, workers = measure(table, names, readers, oracle)
      reopened = CrystalClick::EmbeddedMergeTreeTable.open(path)
      outputs = reopened.part_paths
      raise "wrong active output" unless outputs.size == 1 && File.basename(outputs.first) == "all_1_#{parts}_1"
      scan_start = now
      retained = {% if flag?(:wide_string_view) %}
                   [] of Tuple(Slice(UInt64), CrystalClick::WideStringView)
                 {% else %}
                   [] of Tuple(Slice(UInt64), Slice(String))
                 {% end %}
      reopened.scan_typed(["pk", "v"]) do |batch|
        values = {% if flag?(:wide_string_view) %}
                   batch.string_view_for("v")
                 {% else %}
                   batch.strings_for("v")
                 {% end %}
        keys = batch.values_for("pk", UInt64)
        raise "incomplete output columns" unless keys.size == values.size
        retained << {keys, values}
      end
      scan_end = now
      scan_ns = scan_end - scan_start

      # Consume the exact retained output. A fresh scan could silently
      # validate different data, especially across a mark boundary.
      count = 0
      retained.each do |keys, values|
        keys.each_with_index do |actual, i|
          k, p, row = expected[count]? || raise "unexpected merged row #{count}"
          valid : Bool = {% if flag?(:wide_string_view) %}
            # Match all bytes in place, including embedded NULs. The fixture
            # and its expected row order are identical in both builds.
            value = values[i]
            if fixture
              value.bytes_equal?(fixture[p.to_i][1][row.to_i].to_slice)
            else
              pair = uninitialized UInt8[16]
              IO::ByteFormat::LittleEndian.encode(p, pair.to_slice)
              IO::ByteFormat::LittleEndian.encode(row, pair.to_slice + 8)
              value.bytes_equal?(pair.to_slice)
            end
          {% else %}
            payload = values[i].to_slice
            if fixture
              payload == fixture[p.to_i][1][row.to_i].to_slice
            else
              payload.size == 16 && IO::ByteFormat::LittleEndian.decode(UInt64, payload) == p &&
                IO::ByteFormat::LittleEndian.decode(UInt64, payload + 8) == row
            end
          {% end %}
          unless actual == k && valid
            raise "incorrect merged row #{count}"
          end
          count += 1
        end
      end
      raise "wrong merged row count" unless count == expected.size
      verify_ns = now - scan_end
      comparison_ns = 0_i64
      comparison = "disabled"
      {% if flag?(:wide_compare_probe) %}
        if fixture
          comparison_ns = compare_strings(retained, fixture, expected)
          comparison = {{ flag?(:wide_batch_compare) ? "batch" : "row" }}
        end
      {% end %}
      puts({insert_ns: insert_ns, scan_ns: scan_ns, verify_ns: verify_ns, scan_scope: "retained_columns_v1",
            comparison_ns: comparison_ns, comparison: comparison,
            merge_ns: t1 - t0, start_ns: t0, end_ns: t1, rows: count,
            input_bytes: input_bytes, output_bytes: bytes(outputs), readers: workers}.to_json)
      STDOUT.flush
      FileUtils.rm_r(path) unless ENV["MERGE_KEEP"]? == "1"
    end
  end
end

raise "expected fresh-root shape parts rows-per-part readers rounds" unless ARGV.size == 6
MergeProbe.run(ARGV[0], ARGV[1], ARGV[2].to_i, ARGV[3].to_i, ARGV[4].to_i, ARGV[5].to_i)
