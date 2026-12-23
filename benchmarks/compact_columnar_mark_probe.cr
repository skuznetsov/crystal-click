# Matched Compact MRK4 read/serialization comparison. Build with
# `crystal build --release`; pass a live part and its independently produced
# ClickHouse RowBinary oracle. Reader opens and columnar admission/plan
# preparation are outside each paired timer.
#
#   compact_columnar_mark_probe PART COLUMN ROWBINARY_ORACLE [SAMPLES] [independent|scoped|compare|immutable|reused|reused-slab]
#
# Both routes use the same explicit `columnar: true` open admission so this
# held-out type is accepted and its descriptor is prepared before timing.
# Every pair gets fresh legacy and columnar readers to reset cumulative
# transport budgets. Both routes read every positive mark, retain all mark
# results until serialization, and write to equal-capacity buffered sinks.
# The optional scoped mode runs the columnar route through one mapping scope.
# Compare mode pairs strict scoped and immutable scoped columnar reads.
# Immutable mode measures one reader per sample and isolates write allocations.
# Reused mode holds one mapping for all immutable scans and reports preparation separately.
# Build with -Dcompact_rowbinary_slice to measure a caller-owned Bytes
# destination in reused-slab mode. Both sinks are sized before timing.
# The wider logical codec limits admit both the four- and 64-mark layouts.
require "../src/crystal_click"

module CompactColumnarMarkProbe
  extend self

  TYPE_DECLARATION = "Array(Tuple(x UInt32, y Nullable(Int32)))"
  DEFAULT_SAMPLES  =       200
  WARMUP_PAIRS     =         6
  MAX_NODES        = 1_000_000
  MAX_ELEMENTS     = 1_000_000
  MAX_BYTES        = 64 * 1024 * 1024
  RELEASE_BUILD    = {{ flag?(:release) }}

  struct Sample
    getter read_ms : Float64
    getter write_ms : Float64
    getter total_ms : Float64
    getter read_gc_bytes : UInt64
    getter write_gc_bytes : UInt64
    getter total_gc_bytes : UInt64
    getter output_bytes : Int32

    def initialize(@read_ms : Float64, @write_ms : Float64, @total_ms : Float64,
                   @read_gc_bytes : UInt64, @write_gc_bytes : UInt64, @total_gc_bytes : UInt64, @output_bytes : Int32)
    end
  end

  private def write_varuint(io : IO, value : UInt64) : Nil
    remaining = value
    while remaining >= 0x80_u64
      io.write_byte(((remaining & 0x7f_u64) | 0x80_u64).to_u8)
      remaining >>= 7
    end
    io.write_byte(remaining.to_u8)
  end

  # Re-serialize legacy BinaryValues into the same ClickHouse RowBinary shape
  # emitted directly by CompactColumnarMark#write_row_binary.
  private def write_legacy_element(io : IO, tuple : CrystalClick::BinaryValue) : Nil
    x = tuple.child_at(0)
    y = tuple.child_at(1)
    packed = uninitialized UInt8[9]
    packed_bytes = 0
    4.times do |index|
      packed[packed_bytes] = x.byte_at(index)
      packed_bytes += 1
    end
    if y.is_null?
      packed[packed_bytes] = 1_u8
      packed_bytes += 1
    else
      packed[packed_bytes] = 0_u8
      packed_bytes += 1
      value = y.child_at(0)
      4.times do |index|
        packed[packed_bytes] = value.byte_at(index)
        packed_bytes += 1
      end
    end
    io.write(Bytes.new(packed.to_unsafe, packed_bytes, read_only: true))
  end

  private def write_legacy_mark(io : IO, values : Array(CrystalClick::BinaryValue)) : Nil
    values.each do |row|
      write_varuint(io, row.element_count.to_u64)
      row.element_count.times do |element|
        write_legacy_element(io, row.element_at(element))
      end
    end
  end

  private def open_reader(
    part_path : String,
    column_name : String,
    type : CrystalClick::BinaryDataType,
    limits : CrystalClick::BinaryCodecLimits,
    transport_limits : CrystalClick::CompressedStreamLimits = CrystalClick::CompressedStreamLimits.new,
  ) : CrystalClick::CompactBinaryBulkColumnReader
    CrystalClick::CompactBinaryBulkColumnReader.open(part_path, column_name, type, limits, transport_limits, columnar: true)
  end

  private def read_legacy(reader : CrystalClick::CompactBinaryBulkColumnReader) : Array(Array(CrystalClick::BinaryValue))
    Array(Array(CrystalClick::BinaryValue)).new(reader.mark_count) do |mark|
      # Keep the baseline call shape under comparison: exactly one mark per call.
      reader.read_marks(mark, 1).first
    end
  end

  private def read_columnar(reader : CrystalClick::CompactBinaryBulkColumnReader, mode : String)
    case mode
    when "independent"
      Array.new(reader.mark_count) do |mark|
        reader.read_columnar_mark(mark)
      end
    when "scoped"
      marks = Array(CrystalClick::CompactColumnarMark).new(reader.mark_count)
      reader.each_columnar_mark(0, reader.mark_count) { |mark| marks << mark }
      marks
    when "immutable"
      marks = Array(CrystalClick::CompactColumnarMark).new(reader.mark_count)
      reader.each_columnar_mark(0, reader.mark_count, immutable: true) { |mark| marks << mark }
      marks
    else
      raise ArgumentError.new("columnar mode must be independent, scoped or immutable")
    end
  end

  private def legacy_row_count(marks : Array(Array(CrystalClick::BinaryValue))) : Int64
    marks.sum(&.size.to_i64)
  end

  private def columnar_row_count(marks) : Int64
    marks.sum(&.row_count.to_i64)
  end

  private def serialize_legacy(marks : Array(Array(CrystalClick::BinaryValue)), output : IO) : Nil
    marks.each { |values| write_legacy_mark(output, values) }
    nil
  end

  private def serialize_columnar(marks, output : IO) : Nil
    marks.each { |mark| mark.write_row_binary(output) }
    nil
  end

  private def timed_legacy(
    reader : CrystalClick::CompactBinaryBulkColumnReader,
    oracle : Bytes,
  ) : Sample
    GC.collect
    allocation_start = GC.stats.total_bytes
    scan_started = Time.instant
    marks = read_legacy(reader)
    read_ms = (Time.instant - scan_started).total_milliseconds
    read_gc_bytes = GC.stats.total_bytes - allocation_start
    unless legacy_row_count(marks) == reader.row_count.to_i64
      raise CrystalClick::CorruptPartError.new("legacy scan row count differs from the selected part")
    end

    output = IO::Memory.new(oracle.size)
    write_allocation_start = GC.stats.total_bytes
    write_started = Time.instant
    serialize_legacy(marks, output)
    write_ms = (Time.instant - write_started).total_milliseconds
    write_gc_bytes = GC.stats.total_bytes - write_allocation_start
    total_gc_bytes = GC.stats.total_bytes - allocation_start
    result = output.to_slice
    unless result.size == oracle.size && result == oracle
      raise CrystalClick::CorruptPartError.new("legacy Compact RowBinary output differs from the independent oracle")
    end
    Sample.new(read_ms, write_ms, read_ms + write_ms, read_gc_bytes, write_gc_bytes, total_gc_bytes, result.size)
  end

  private def timed_columnar(
    reader : CrystalClick::CompactBinaryBulkColumnReader,
    oracle : Bytes,
    mode : String,
  ) : Sample
    timed_columnar_scan(reader, oracle, reader.mark_row_counts) { read_columnar(reader, mode) }
  end

  private def timed_columnar_scan(reader, oracle : Bytes, grid : Array(UInt64), & : -> Array(CrystalClick::CompactColumnarMark)) : Sample
    GC.collect
    allocation_start = GC.stats.total_bytes
    scan_started = Time.instant
    marks = yield
    read_ms = (Time.instant - scan_started).total_milliseconds
    read_gc_bytes = GC.stats.total_bytes - allocation_start
    unless marks.size == grid.size && marks.each_with_index.all? { |mark, index| mark.row_count.to_u64 == grid[index] } &&
           columnar_row_count(marks) == reader.row_count.to_i64
      raise CrystalClick::CorruptPartError.new("columnar scan row count differs from the selected part")
    end

    output = IO::Memory.new(oracle.size)
    write_allocation_start = GC.stats.total_bytes
    write_started = Time.instant
    serialize_columnar(marks, output)
    write_ms = (Time.instant - write_started).total_milliseconds
    write_gc_bytes = GC.stats.total_bytes - write_allocation_start
    total_gc_bytes = GC.stats.total_bytes - allocation_start
    result = output.to_slice
    unless result.size == oracle.size && result == oracle
      raise CrystalClick::CorruptPartError.new("columnar Compact RowBinary output differs from the independent oracle")
    end
    Sample.new(read_ms, write_ms, read_ms + write_ms, read_gc_bytes, write_gc_bytes, total_gc_bytes, result.size)
  end

  private def timed_reused(reader, session, oracle : Bytes, grid : Array(UInt64)) : Sample
    timed_columnar_scan(reader, oracle, grid) do
      marks = Array(CrystalClick::CompactColumnarMark).new(reader.mark_count)
      session.each_columnar_mark(0, reader.mark_count) { |mark| marks << mark }
      marks
    end
  end

  # The callback keeps the borrowed lanes alive through serialization.
  # Scan admission, decoding and the final source stamp check are timed.
  private def timed_reused_slab(reader, session, oracle : Bytes, grid : Array(UInt64)) : Sample
    GC.collect
    allocation_start = GC.stats.total_bytes
    scan_started = Time.instant
    read_ms = 0.0
    write_ms = 0.0
    read_gc_bytes = 0_u64
    write_gc_bytes = 0_u64
    total_gc_bytes = 0_u64
    output_bytes = 0
    release_started = Time.instant
    release_gc_start = 0_u64
    session.with_reusable_columnar_scan(0, reader.mark_count) do |scan|
      read_ms = (Time.instant - scan_started).total_milliseconds
      read_gc_bytes = GC.stats.total_bytes - allocation_start
      unless scan.mark_count == grid.size && scan.row_count == reader.row_count &&
             grid.each_with_index.all? { |rows, index| scan.mark_row_count(index).to_u64 == rows }
        raise CrystalClick::CorruptPartError.new("columnar scan row count differs from the selected part")
      end
      output = {% if flag?(:compact_rowbinary_slice) %}
                 Bytes.new(oracle.size)
               {% else %}
                 IO::Memory.new(oracle.size)
               {% end %}
      write_allocation_start = GC.stats.total_bytes
      write_started = Time.instant
      written = scan.write_row_binary(output)
      write_ms = (Time.instant - write_started).total_milliseconds
      write_gc_bytes = GC.stats.total_bytes - write_allocation_start
      total_gc_bytes = GC.stats.total_bytes - allocation_start
      result = {% if flag?(:compact_rowbinary_slice) %}
                 output[0, written]
               {% else %}
                 output.to_slice
               {% end %}
      unless result.size == oracle.size && result == oracle
        raise CrystalClick::CorruptPartError.new("columnar Compact RowBinary output differs from the independent oracle")
      end
      output_bytes = result.size
      release_gc_start = GC.stats.total_bytes
      release_started = Time.instant
    end
    release_ms = (Time.instant - release_started).total_milliseconds
    release_gc_bytes = GC.stats.total_bytes - release_gc_start
    read_ms += release_ms
    read_gc_bytes += release_gc_bytes
    total_gc_bytes += release_gc_bytes
    Sample.new(read_ms, write_ms, read_ms + write_ms, read_gc_bytes, write_gc_bytes, total_gc_bytes, output_bytes)
  end

  private def percentile(values : Array(Float64), percent : Float64) : Float64
    ordered = values.sort
    percent_hundredths = (percent * 100.0).to_i32
    rank = ((ordered.size * percent_hundredths + 99) // 100 - 1).clamp(0, ordered.size - 1)
    ordered[rank]
  end

  private def median(values : Array(Float64)) : Float64
    ordered = values.sort
    middle = ordered.size // 2
    if ordered.size.odd?
      ordered[middle]
    else
      (ordered[middle - 1] + ordered[middle]) / 2.0
    end
  end

  private def median(values : Array(UInt64)) : UInt64
    ordered = values.sort
    middle = ordered.size // 2
    if ordered.size.odd?
      ordered[middle]
    else
      ((ordered[middle - 1].to_u128 + ordered[middle].to_u128) // 2_u128).to_u64
    end
  end

  private def print_summary(route : String, samples : Array(Sample), extended : Bool = false) : Nil
    allocations = if extended
                    [median(samples.map(&.read_gc_bytes)).to_s,
                     percentile(samples.map(&.read_gc_bytes.to_f64), 0.95).to_u64.to_s,
                     median(samples.map(&.write_gc_bytes)).to_s,
                     percentile(samples.map(&.write_gc_bytes.to_f64), 0.95).to_u64.to_s,
                     median(samples.map(&.total_gc_bytes)).to_s,
                     percentile(samples.map(&.total_gc_bytes.to_f64), 0.95).to_u64.to_s]
                  else
                    [median(samples.map(&.read_gc_bytes)).to_s, median(samples.map(&.total_gc_bytes)).to_s]
                  end
    puts [
      "summary",
      route,
      median(samples.map(&.read_ms)).to_s,
      percentile(samples.map(&.read_ms), 0.95).to_s,
      median(samples.map(&.write_ms)).to_s,
      percentile(samples.map(&.write_ms), 0.95).to_s,
      median(samples.map(&.total_ms)).to_s,
      percentile(samples.map(&.total_ms), 0.95).to_s,
    ].concat(allocations).join(',')
    nil
  end

  private def run(part_path : String, column_name : String, oracle_path : String, sample_count : Int32, mode : String) : Nil
    unless sample_count >= 20 && sample_count <= 10_000
      raise ArgumentError.new("sample count must be between 20 and 10000")
    end
    unless mode == "independent" || mode == "scoped" || mode == "compare" || mode == "immutable" || mode == "reused" || mode == "reused-slab"
      raise ArgumentError.new("columnar mode must be independent, scoped, compare, immutable, reused or reused-slab")
    end
    oracle_text = File.read(oracle_path)
    oracle = oracle_text.to_slice
    raise ArgumentError.new("RowBinary oracle is empty") if oracle.empty?
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse(TYPE_DECLARATION) ||
           raise CrystalClick::UnsupportedFormatError.new("probe type is not admitted")
    physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
    unless physical.mode == CrystalClick::CompactMarkFormat::Mrk4
      raise CrystalClick::UnsupportedFormatError.new("probe accepts only Compact MRK4 parts")
    end
    unless physical.row_count > 0_u64 && physical.granule_count > 0
      raise CrystalClick::CorruptPartError.new("probe part must contain positive rows and marks")
    end

    # Equal explicit limits let both readers handle the four-mark equal-row
    # case, where one mark has more than the production default 4096 node cap.
    limits = CrystalClick::BinaryCodecLimits.new(
      max_depth: CrystalClick::BinaryCodecLimits::DEFAULT_MAX_DEPTH,
      max_nodes: MAX_NODES,
      max_elements: MAX_ELEMENTS,
      max_bytes: MAX_BYTES,
    )

    puts "crystal_version=#{Crystal::VERSION}"
    puts "release_build=#{RELEASE_BUILD}"
    puts "gc=default Boehm via GC.stats.total_bytes"
    puts "part_path=#{part_path}"
    puts "column=#{column_name}"
    puts "type=#{TYPE_DECLARATION}"
    puts "mark_format=MRK4"
    puts "rows=#{physical.row_count}"
    puts "positive_marks=#{physical.granule_count}"
    puts "oracle_bytes=#{oracle.size}"
    puts "limits=max_depth:#{limits.max_depth},max_nodes:#{limits.max_nodes},max_elements:#{limits.max_elements},max_bytes:#{limits.max_bytes}"
    puts "columnar_physical_mode=#{mode}"
    if mode == "immutable" || mode == "reused" || mode == "reused-slab"
      puts "measured_samples=#{sample_count} warmup_samples=#{WARMUP_PAIRS}"
      if mode == "reused" || mode == "reused-slab"
        puts "reader_open_scope=one_reader_per_process,columnar:true,descriptor_preparation_excluded"
        puts "mapping_scope=one_prepared_mapping_per_process,fresh_scan_per_sample"
      else
        puts "reader_open_scope=one_fresh_reader_per_sample_outside_timers,columnar:true,descriptor_preparation_excluded"
      end
      puts "write_gc_scope=serialize_only_excluding_sink"
    else
      puts "measured_pairs=#{sample_count} warmup_pairs=#{WARMUP_PAIRS}"
      puts "reader_open_scope=two_fresh_readers_per_pair_outside_timers,columnar:true_for_both,descriptor_preparation_excluded"
      puts "order=alternating_reader_open_and_scan_order"
    end
    puts "read_scope=all_positive_marks_and_materialized_mark_results"
    if {{ flag?(:compact_rowbinary_slice) }} && mode == "reused-slab"
      puts "write_scope=all_rows_to_Bytes(capacity=oracle_bytes)"
    else
      puts "write_scope=all_rows_to_IO::Memory(capacity=oracle_bytes)"
    end
    puts "latency_scope=read_plus_write; excludes row_count_check_and_sink_construction; total_gc_includes_sink"
    puts(mode == "immutable" || mode == "reused" || mode == "reused-slab" ? "sample,route,read_ms,write_ms,total_ms,read_gc_bytes,write_gc_bytes,total_gc_bytes,output_bytes" : "sample,route,read_ms,write_ms,total_ms,read_gc_bytes,write_gc_bytes,output_bytes")

    if mode == "reused" || mode == "reused-slab"
      # Each scan retains its ordinary cumulative charges. Scale only the
      # benchmark's transport ceilings by the bounded number of operations.
      operations = sample_count.to_i64 + WARMUP_PAIRS + 2
      defaults = CrystalClick::CompressedStreamLimits.new
      transport = CrystalClick::CompressedStreamLimits.new(
        max_file_bytes: defaults.max_file_bytes * operations,
        max_records: defaults.max_records * operations,
        max_decoded_bytes: defaults.max_decoded_bytes * operations,
        max_result_bytes: defaults.max_result_bytes * operations,
      )
      puts "transport_budget_operations=#{operations}"
      reader = open_reader(part_path, column_name, type, limits, transport)
      unless reader.mark_count == physical.granule_count && reader.row_count == physical.row_count
        raise CrystalClick::CorruptPartError.new("reader disagrees with admitted part")
      end
      grid = reader.mark_row_counts
      samples = [] of Sample
      GC.collect
      prep_alloc = GC.stats.total_bytes
      prep_started = Time.instant
      {% if flag?(:nested_columnar_profile) %}
        CrystalClick::NestedColumnarProfile.start
      {% end %}
      reader.with_reused_columnar_mmap do |session|
        prep_ms = (Time.instant - prep_started).total_milliseconds
        prep_bytes = GC.stats.total_bytes - prep_alloc
        {% if flag?(:nested_columnar_profile) %}
          prep_profile = CrystalClick::NestedColumnarProfile.finish
          puts "preparation_profile=#{prep_profile}"
        {% end %}
        puts "preparation_ms=#{prep_ms}"
        puts "preparation_gc_bytes=#{prep_bytes}"
        (WARMUP_PAIRS + sample_count).times do |index|
          {% if flag?(:nested_columnar_profile) %}
            CrystalClick::NestedColumnarProfile.start
          {% end %}
          sample = if mode == "reused-slab"
                     if session.responds_to?(:with_reusable_columnar_scan)
                       timed_reused_slab(reader, session, oracle, grid)
                     else
                       raise ArgumentError.new("reused-slab is unavailable in this reader")
                     end
                   else
                     timed_reused(reader, session, oracle, grid)
                   end
          puts "first_scan_read_ms=#{sample.read_ms}" if index == 0
          puts "first_scan_read_gc_bytes=#{sample.read_gc_bytes}" if index == 0
          {% if flag?(:nested_columnar_profile) %}
            profile = CrystalClick::NestedColumnarProfile.finish
            puts "scan_profile=#{profile}" if index < WARMUP_PAIRS
          {% end %}
          if index >= WARMUP_PAIRS
            samples << sample
            puts [index - WARMUP_PAIRS, mode, sample.read_ms, sample.write_ms, sample.total_ms,
                  sample.read_gc_bytes, sample.write_gc_bytes, sample.total_gc_bytes, sample.output_bytes].join(',')
            {% if flag?(:nested_columnar_profile) %}
              puts "profile=#{profile}"
            {% end %}
          end
        end
      end
      puts "summary_header,route,p50_read_ms,p95_read_ms,p50_write_ms,p95_write_ms,p50_total_ms,p95_total_ms,p50_read_gc_bytes,p95_read_gc_bytes,p50_write_gc_bytes,p95_write_gc_bytes,p50_total_gc_bytes,p95_total_gc_bytes"
      print_summary(mode, samples, true)
      return
    end

    if mode == "immutable"
      samples = [] of Sample
      (WARMUP_PAIRS + sample_count).times do |index|
        reader = open_reader(part_path, column_name, type, limits)
        unless reader.mark_count == physical.granule_count && reader.row_count == physical.row_count
          raise CrystalClick::CorruptPartError.new("reader disagrees with admitted part")
        end
        {% if flag?(:nested_columnar_profile) %}
          CrystalClick::NestedColumnarProfile.start
        {% end %}
        sample = timed_columnar(reader, oracle, "immutable")
        {% if flag?(:nested_columnar_profile) %}
          profile = CrystalClick::NestedColumnarProfile.finish
        {% end %}
        if index >= WARMUP_PAIRS
          samples << sample
          puts [index - WARMUP_PAIRS, "immutable", sample.read_ms, sample.write_ms, sample.total_ms,
                sample.read_gc_bytes, sample.write_gc_bytes, sample.total_gc_bytes, sample.output_bytes].join(',')
          {% if flag?(:nested_columnar_profile) %}
            puts "profile=#{profile}"
          {% end %}
        end
      end
      puts "summary_header,route,p50_read_ms,p95_read_ms,p50_write_ms,p95_write_ms,p50_total_ms,p95_total_ms,p50_read_gc_bytes,p95_read_gc_bytes,p50_write_gc_bytes,p95_write_gc_bytes,p50_total_gc_bytes,p95_total_gc_bytes"
      print_summary("immutable", samples, true)
      return
    end

    legacy_samples = [] of Sample
    columnar_samples = [] of Sample
    total_pairs = WARMUP_PAIRS + sample_count
    total_pairs.times do |pair|
      strict_first = pair.even? != (mode == "compare" && ENV["PROBE_REVERSE"]? == "1")
      # Each route gets the same open boundary and a fresh transport budget.
      if strict_first
        legacy_reader = open_reader(part_path, column_name, type, limits)
        columnar_reader = open_reader(part_path, column_name, type, limits)
      else
        columnar_reader = open_reader(part_path, column_name, type, limits)
        legacy_reader = open_reader(part_path, column_name, type, limits)
      end
      unless legacy_reader.mark_count == physical.granule_count && columnar_reader.mark_count == physical.granule_count &&
             legacy_reader.row_count == physical.row_count && columnar_reader.row_count == physical.row_count &&
             legacy_reader.ordinary_profile == columnar_reader.ordinary_profile
        raise CrystalClick::CorruptPartError.new("paired readers disagree with the admitted part row/mark grid or stream profile")
      end
      if pair == 0
        profile_name = legacy_reader.ordinary_profile.with_size_stream? ? "with_size_stream" : "single_stream"
        puts "ordinary_profile=#{profile_name}"
      end

      if mode == "compare"
        if strict_first
          legacy = timed_columnar(legacy_reader, oracle, "scoped")
          columnar = timed_columnar(columnar_reader, oracle, "immutable")
        else
          columnar = timed_columnar(columnar_reader, oracle, "immutable")
          legacy = timed_columnar(legacy_reader, oracle, "scoped")
        end
      elsif pair.even?
        legacy = timed_legacy(legacy_reader, oracle)
        columnar = timed_columnar(columnar_reader, oracle, mode)
      else
        columnar = timed_columnar(columnar_reader, oracle, mode)
        legacy = timed_legacy(legacy_reader, oracle)
      end

      if pair >= WARMUP_PAIRS
        sample = pair - WARMUP_PAIRS
        legacy_samples << legacy
        columnar_samples << columnar
        puts [sample, mode == "compare" ? "strict" : "legacy", legacy.read_ms, legacy.write_ms, legacy.total_ms,
              legacy.read_gc_bytes, legacy.total_gc_bytes, legacy.output_bytes].join(',')
        puts [sample, mode == "compare" ? "immutable" : "columnar", columnar.read_ms, columnar.write_ms, columnar.total_ms,
              columnar.read_gc_bytes, columnar.total_gc_bytes, columnar.output_bytes].join(',')
      end
    end

    puts "summary_header,route,p50_read_ms,p95_read_ms,p50_write_ms,p95_write_ms,p50_total_ms,p95_total_ms,median_read_gc_bytes,median_total_gc_bytes"
    print_summary(mode == "compare" ? "strict" : "legacy", legacy_samples)
    print_summary(mode == "compare" ? "immutable" : "columnar", columnar_samples)
    nil
  end

  def main : Nil
    unless ARGV.size >= 3 && ARGV.size <= 5
      STDERR.puts "usage: compact_columnar_mark_probe PART COLUMN ROWBINARY_ORACLE [SAMPLES] [independent|scoped|compare|immutable|reused]"
      exit(2)
    end
    part_path = ARGV[0]
    column_name = ARGV[1]
    oracle_path = ARGV[2]
    sample_count = ARGV.size >= 4 ? ARGV[3].to_i32 : DEFAULT_SAMPLES
    mode = ARGV.size == 5 ? ARGV[4] : "independent"
    run(part_path, column_name, oracle_path, sample_count, mode)
  end
end

CompactColumnarMarkProbe.main
