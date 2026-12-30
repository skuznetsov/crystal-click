require "./spec_helper"

# Observe the real encoders, including worker exceptions, without a production hook.
class CrystalClick::PartWriterInfrastructure::StreamEncoding
  class_property parallel_probe : Proc(Symbol, Nil)?

  def self.encode_wide_words(raw : Bytes, workspace : LZ4Workspace, *, keys : Bool) : Bytes
    parallel_probe.try &.call(:key) if keys
    previous_def
  end

  def self.encode_lz4_record_frame(raw : Bytes, workspace : LZ4Workspace) : Bytes
    parallel_probe.try &.call(:strings)
    previous_def
  end
end

private alias ParallelEncoder = CrystalClick::PartWriterInfrastructure::StreamEncoding

private def with_parallel_insert(&)
  parent = File.tempname("parallel-wide")
  Dir.mkdir(parent)
  begin
    keys = Slice(UInt64).new(8193) { |i| (i // 2).to_u64 }
    values = Slice(String).new(keys.size) { |i| i % 7 == 0 ? "" : "v\0#{i % 37}" * 9 }
    yield parent, keys, values
  ensure
    ParallelEncoder.parallel_probe = nil
    FileUtils.rm_rf(parent)
  end
end

private def write_parallel_fixture(parent, keys, values, name = "part")
  CrystalClick::WidePartWriter.write_uint64_string_pair(
    File.join(parent, name), "pk", keys, "v", values, 8192)
end

describe "bounded WidePart stream compression" do
  it "keeps a small part on its caller" do
    with_parallel_insert do |parent, keys, values|
      caller = Fiber.current
      seen = [] of Symbol
      ParallelEncoder.parallel_probe = ->(lane : Symbol) {
        raise "unexpected worker" unless Fiber.current == caller
        seen << lane
        nil
      }
      write_parallel_fixture(parent, keys[0, 16], values[0, 16])
      seen.should eq([:key, :strings])
    end
  end

  {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
    it "limits overlap by the largest payload mark, not the full part" do
      with_parallel_insert do |parent, keys, _|
        caller = Fiber.current
        input = Slice(String).new(keys.size, "")
        input[0] = "x" * ((1 << 22) + 1)
        ParallelEncoder.parallel_probe = ->(_lane : Symbol) {
          raise "oversized mark dispatched" unless Fiber.current == caller
          nil
        }
        write_parallel_fixture(parent, keys, input, "large")
        input[0] = "x" * (1 << 22)
        input[8192] = "y"
        seen = 0
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :strings
            raise "multi-mark part stayed serial" if Fiber.current == caller
            seen += 1
          end
          nil
        }
        write_parallel_fixture(parent, keys, input, "split")
        seen.should eq(2)
      end
    end

    it "overlaps the encoders and drains both marks before returning" do
      with_parallel_insert do |parent, keys, values|
        caller = Fiber.current
        started = Channel(Nil).new(1)
        resume = Channel(Nil).new(1)
        nkeys = 0
        nstrings = 0
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :key
            raise "key left the caller" unless Fiber.current == caller
            nkeys += 1
            if nkeys == 1
              select
              when started.receive
                resume.send(nil)
              when timeout(3.seconds)
                raise "String encoder did not overlap"
              end
            end
          else
            raise "String encoder stayed serial" if Fiber.current == caller
            nstrings += 1
            if nstrings == 1
              started.send(nil)
              select
              when resume.receive
              when timeout(3.seconds)
                raise "key encoder did not overlap"
              end
            end
          end
          nil
        }
        write_parallel_fixture(parent, keys, values)
        {nkeys, nstrings}.should eq({2, 2})
      end
    end
  {% end %}
end

{% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  module CrystalClick::WidePartWriter
    class_property fail_pair_metadata = false

    private def self.write_pair_metadata(stage, key_name, keys, value_name, rows_per_mark)
      raise IO::Error.new("metadata fault") if fail_pair_metadata
      previous_def
    end

    def self.with_busy_string_worker(&)
      raise "slot already occupied" unless @@string_worker_busy.compare_and_set(0, 1)[1]
      begin
        yield
      ensure
        @@string_worker_busy.set(0)
      end
    end
  end

  describe "WidePart compression under contention and failure" do
    it "writes identical files with the slot busy, including empty and short marks" do
      with_parallel_insert do |parent, keys, values|
        caller = Fiber.current
        [values, Slice(String).new(keys.size, ""), Slice(String).new(1, "x" * 131072)].each_with_index do |input, i|
          part_keys = keys[0, input.size]
          ParallelEncoder.parallel_probe = ->(_lane : Symbol) {
            raise "contending writer spawned a helper" unless Fiber.current == caller
            nil
          }
          serial = CrystalClick::WidePartWriter.with_busy_string_worker do
            write_parallel_fixture(parent, part_keys, input, "serial-#{i}")
          end
          ParallelEncoder.parallel_probe = ->(lane : Symbol) {
            raise "missed worker" if lane == :strings && Fiber.current == caller
            nil
          }
          concurrent = write_parallel_fixture(parent, part_keys, input, "parallel-#{i}")
          Dir.children(concurrent).sort.should eq(Dir.children(serial).sort)
          Dir.children(serial).each do |file|
            File.read(File.join(concurrent, file)).should eq(File.read(File.join(serial, file)))
          end
        end
      end
    end

    it "reuses the worker after a fault following a fully encoded mark" do
      with_parallel_insert do |parent, keys, values|
        calls = 0
        caller = Fiber.current
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :strings
            raise "missed worker" if Fiber.current == caller
            calls += 1
            raise IO::Error.new("second mark") if calls == 2
          end
          nil
        }
        expect_raises(IO::Error, "second mark") { write_parallel_fixture(parent, keys, values) }
        Dir.children(parent).should be_empty
        values[0] = "new first row"
        retried = write_parallel_fixture(parent, keys, values)
        calls.should eq(4)
        ParallelEncoder.parallel_probe = nil
        serial = CrystalClick::WidePartWriter.with_busy_string_worker do
          write_parallel_fixture(parent, keys, values, "serial")
        end
        Dir.children(retried).sort.should eq(Dir.children(serial).sort)
        Dir.children(serial).each do |file|
          File.read(File.join(retried, file)).should eq(File.read(File.join(serial, file)))
        end
      end
    end

    it "reuses one worker and keeps its event descriptors bounded" do
      with_parallel_insert do |parent, keys, values|
        workers = Set(UInt64).new
        caller = Fiber.current
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :strings
            raise "missed worker" if Fiber.current == caller
            workers << Fiber.current.object_id
          end
          nil
        }
        fds = Dir.exists?("/proc/self/fd") ? "/proc/self/fd" : "/dev/fd"
        2.times { |i| write_parallel_fixture(parent, keys, values, "warm-#{i}") }
        before = Dir.children(fds).size if Dir.exists?(fds)
        16.times { |i| write_parallel_fixture(parent, keys, values, "part-#{i}") }
        workers.size.should eq(1)
        Dir.children(fds).size.should be <= before + 2 if before
      end
    end

    it "drains before cleanup and reports a String failure before metadata" do
      with_parallel_insert do |parent, keys, values|
        begin
          CrystalClick::WidePartWriter.fail_pair_metadata = true
          expect_raises(IO::Error, "metadata fault") { write_parallel_fixture(parent, keys, values) }
          Dir.children(parent).should be_empty
          ParallelEncoder.parallel_probe = ->(lane : Symbol) {
            if lane == :strings
              Thread.sleep(15.milliseconds)
              raise IO::Error.new("strings fault")
            end
            nil
          }
          expect_raises(IO::Error, "strings fault") { write_parallel_fixture(parent, keys, values) }
          Dir.children(parent).should be_empty
        ensure
          CrystalClick::WidePartWriter.fail_pair_metadata = false
          ParallelEncoder.parallel_probe = nil
        end
        write_parallel_fixture(parent, keys, values)
      end
    end

    {% for fault in [:key, :strings, :both] %}
      it "drains both lanes after {{fault.id}} failure and releases the slot" do
        with_parallel_insert do |parent, keys, values|
          finished = Atomic(Int32).new(0)
          caller = Fiber.current
          ParallelEncoder.parallel_probe = ->(lane : Symbol) {
            if lane == :strings
              raise "expected isolated compressor" if Fiber.current == caller
              Thread.sleep(15.milliseconds)
              finished.set(1)
              raise IO::Error.new("strings fault") unless {{fault}} == :key
            else
              raise IO::Error.new("key fault") unless {{fault}} == :strings
            end
            nil
          }
          message = {{fault}} == :strings ? "strings fault" : "key fault"
          expect_raises(IO::Error, message) { write_parallel_fixture(parent, keys, values) }
          finished.get.should eq(1)
          Dir.children(parent).should be_empty
          ParallelEncoder.parallel_probe = ->(lane : Symbol) {
            raise "slot leaked" if lane == :strings && Fiber.current == caller
            nil
          }
          write_parallel_fixture(parent, keys, values)
          Dir.children(parent).should eq(["part"])
        end
      end
    {% end %}
  end
{% end %}

{% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  module CrystalClick::WidePartWriter
    class_property fail_pending_stage = false
    class_property claim_after_drain = false

    private def self.create_stage(parent : String) : String
      raise IO::Error.new("stage fault") if fail_pending_stage
      previous_def
    end

    private def self.validate_staged_string_part(
      stage : String, key_name : String, value_name : String, keys : Slice(UInt64),
      values : Slice(String), rows_per_mark : Int32,
      parallel_eligible : Bool = false,
    ) : Nil
      if claim_after_drain
        raise "worker held past drain" unless @@string_worker_busy.compare_and_set(0, 1)[1]
      end
      previous_def
    end

    # Simulate a second writer claiming the slot during the first writer's
    # readback. The first writer's outer ensure must leave that lease alone.
    def self.check_lease_during_readback(&)
      self.claim_after_drain = true
      begin
        yield
        raise "second lease was cleared" unless @@string_worker_busy.get == 1
      ensure
        self.claim_after_drain = false
        @@string_worker_busy.set(0)
      end
    end
  end

  private class OverlapAdmissionTable < CrystalClick::EmbeddedMergeTreeTable
    property on_admission : Proc(Nil)?

    def initialize(root : String)
      super(root, "pk", "v")
    end

    private def read_part_metadata(part_path : String, name : String) : String
      on_admission.try &.call if name == "columns.txt"
      super(part_path, name)
    end
  end

  describe "String encoding during catalog admission" do
    it "can encode before admission finishes, without creating a stage" do
      with_parallel_insert do |parent, keys, values|
        root = File.join(parent, "table")
        writer = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
        old = writer.insert(Slice[0_u64], Slice["old"])
        table = OverlapAdmissionTable.new(root)
        caller = Fiber.current
        started = Atomic(Int32).new(0)
        calls = 0
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :strings
            raise "missing worker" if caller == Fiber.current
            started.set(1)
          end
          nil
        }
        table.on_admission = -> {
          deadline = Time.instant + 2.seconds
          while started.get == 0 && Time.instant < deadline
            Thread.sleep(1.millisecond)
          end
          started.get.should eq(1)
          Dir.children(File.join(root, "parts")).should eq([old])
          Dir.children(File.join(root, "committed")).should eq([old])
          calls += 1
          nil
        }
        table.insert(keys, values).should eq("all_2_2_0")
        calls.should eq(1)
      end
    end

    it "drains cancelled jobs, preserves catalog errors, and lets a healthy retry dispatch" do
      with_parallel_insert do |parent, keys, values|
        root = File.join(parent, "catalog")
        table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
        old = table.insert(Slice[0_u64], Slice["old"])
        columns = File.join(root, "parts", old, "columns.txt")
        original = File.read(columns)
        File.write(columns, "broken")
        caller = Fiber.current
        {true, false}.each do |fail_worker|
          entered = Atomic(Int32).new(0)
          ParallelEncoder.parallel_probe = ->(lane : Symbol) {
            raise "unexpected key write" if lane == :key
            raise "missing worker" if caller == Fiber.current
            entered.add(1)
            raise IO::Error.new("worker failed") if fail_worker
            nil
          }
          expect_raises(CrystalClick::UnsupportedFormatError, "schema") { table.insert(keys, values) }
          entered.get.should eq(1)
          Dir.children(File.join(root, "parts")).should eq([old])
          Dir.children(File.join(root, "committed")).should eq([old])
        end
        expect_raises(CrystalClick::UnsupportedFormatError, "schema") do
          table.insert(keys, values, rows_per_mark: CrystalClick::WidePartWriter::MAX_ROWS_PER_MARK + 1)
        end
        File.write(columns, original)
        calls = Atomic(Int32).new(0)
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :strings
            raise "lease lost" if caller == Fiber.current
            calls.add(1)
          end
          nil
        }
        table.insert(keys, values).should eq("all_2_2_0")
        calls.get.should eq(2)
      end
    end

    it "keeps serial bytes for empty, one-row, and multi-mark deferred streams" do
      with_parallel_insert do |parent, keys, values|
        empty = Slice(String).new(keys.size, "")
        first_empty = empty.dup
        first_empty[8192] = "z"
        {empty, first_empty, values, Slice["abc" * 65536]}.each_with_index do |input, i|
          root = File.join(parent, "table-#{i}")
          table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
          serial = CrystalClick::WidePartWriter.with_busy_string_worker do
            table.insert(keys[0, input.size], input)
          end
          parallel = table.insert(keys[0, input.size], input)
          a = File.join(root, "parts", serial)
          b = File.join(root, "parts", parallel)
          Dir.children(a).sort.should eq(Dir.children(b).sort)
          Dir.children(a).each do |file|
            File.read(File.join(a, file)).should eq(File.read(File.join(b, file)))
          end
        end
      end
    end

    it "keeps a short length frame alive when the first payload reuses its storage" do
      with_parallel_insert do |parent, keys, _|
        table = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "tiny"), "pk", "v")
        # The second length encode can mask a stale borrowed frame if
        # both marks happen to have identical lengths.
        values = Slice(String).new(keys.size, "x")
        values[32] = "yy"
        table.insert(keys, values, rows_per_mark: 32).should eq("all_1_1_0")
      end
    end

    it "cancels before handoff when stage creation fails and releases the slot before readback" do
      with_parallel_insert do |parent, keys, values|
        root = File.join(parent, "lease")
        table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
        writer = CrystalClick::WidePartWriter
        writer.fail_pending_stage = true
        begin
          expect_raises(IO::Error, "stage fault") { table.insert(keys, values) }
          Dir.children(File.join(root, "parts")).should be_empty
          Dir.children(File.join(root, "committed")).should be_empty
        ensure
          writer.fail_pending_stage = false
        end
        caller = Fiber.current
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          raise "missed dispatch" if lane == :strings && Fiber.current == caller
          nil
        }
        writer.check_lease_during_readback do
          table.insert(keys, values).should eq("all_1_1_0")
        end
      end
    end
  end
{% end %}

# Exercise the exact leased implementation without exposing it in the SDK.
module CrystalClick::WidePartWriter
  def self.test_worker_scratch(&)
    scratch = LeafStreamWriter::Scratch.new
    yield scratch
  ensure
    scratch.try &.clear
  end
end

describe "private String worker buffers" do
  it "clears payloads, sizes and compressed output before the next borrow" do
    CrystalClick::WidePartWriter.test_worker_scratch do |scratch|
      sizes = scratch.sizes
      raw = scratch.raw(8192)
      frame = scratch.frame(raw, 9000)
      raw.all?(&.zero?).should be_true
      frame.all?(&.zero?).should be_true
      raw.fill(0xa5_u8)
      sizes.fill(0xe2_u8)
      frame.fill(0x49_u8)
      expect_raises(ArgumentError, /overlaps/) { scratch.frame(frame, 256) }
      scratch.clear
      raw.all?(&.zero?).should be_true
      sizes.all?(&.zero?).should be_true
      frame.all?(&.zero?).should be_true
      scratch.raw(17).to_unsafe.should eq(raw.to_unsafe)
      scratch.frame(raw, 20).to_unsafe.should eq(frame.to_unsafe)
      scratch.raw(17).fill(0xee_u8)
      scratch.clear
      scratch.raw(16384).all?(&.zero?).should be_true
      scratch.frame(raw, 18000).all?(&.zero?).should be_true
    end
  end

  it "clears replaced buffers and never retains oversized requests" do
    CrystalClick::WidePartWriter.test_worker_scratch do |scratch|
      raw = scratch.raw(1024)
      frame = scratch.frame(raw, 1200)
      raw.fill(0xa5_u8)
      frame.fill(0x49_u8)
      expect_raises(ArgumentError, /overlaps/) { scratch.frame(frame, 140000) }
      frame.all? { |b| b == 0x49_u8 }.should be_true
      bigger = scratch.raw(131072)
      output = scratch.frame(bigger, 140000)
      raw.all?(&.zero?).should be_true
      frame.all?(&.zero?).should be_true
      bigger.all?(&.zero?).should be_true
      output.all?(&.zero?).should be_true
      limit = 256 << 10
      bigger = scratch.raw(limit)
      bigger.fill(0xfe_u8)
      huge = scratch.raw(limit + 1)
      huge_frame = scratch.frame(huge, (3 << 20) + 9000)
      huge.to_unsafe.should_not eq(bigger.to_unsafe)
      huge_frame.to_unsafe.should_not eq(output.to_unsafe)
      scratch.clear
      bigger.all?(&.zero?).should be_true
      scratch.raw(1).to_unsafe.should eq(bigger.to_unsafe)
      scratch.frame(bigger, 1).to_unsafe.should eq(output.to_unsafe)
    end
  end
end

# Observe releases in the spec build without reading freed memory.
module CrystalClick::WidePartWriter
  class_property temporary_probe : Proc(Int32, Nil)?

  class LeafStreamWriter
    class Scratch
      class Buffer
        private def release_temporary : Nil
          size = @temporary.size
          previous_def
          CrystalClick::WidePartWriter.temporary_probe.try &.call(size) unless size == 0
        end
      end
    end
  end
end

describe "oversized String worker buffers" do
  it "checks aliasing before growth and releases only whole oversized allocations" do
    released = [] of Int32
    writer = CrystalClick::WidePartWriter
    writer.temporary_probe = ->(size : Int32) { released << size; nil }
    writer.test_worker_scratch do |scratch|
      a = 300_001
      b = 400_003
      raw = scratch.raw(a)
      raw.fill(0xab_u8)
      frame = scratch.frame(raw, a + 2000)
      frame.fill(0x74_u8)
      expect_raises(ArgumentError, /overlaps/) { scratch.frame(frame[1..], b) }
      frame.all? { |x| x == 0x74_u8 }.should be_true
      released.should be_empty
      more = scratch.raw(b)
      more.all?(&.zero?).should be_true
      released.should eq([a])
      scratch.frame(more, b + 2000).all?(&.zero?).should be_true
      released.should eq([a, a + 2000])
      scratch.clear
      scratch.clear
      released.should eq([a, a + 2000, b, b + 2000])
    end
  ensure
    CrystalClick::WidePartWriter.temporary_probe = nil
  end

  it "can replace the frame after a failure between release and reallocation" do
    writer = CrystalClick::WidePartWriter
    released = [] of Int32
    writer.temporary_probe = ->(size : Int32) {
      released << size
      raise IO::Error.new("growth fault") if released.size == 1
      nil
    }
    writer.test_worker_scratch do |scratch|
      raw = scratch.raw(300_001)
      scratch.frame(raw, 302_001).fill(0xab_u8)
      expect_raises(IO::Error, "growth fault") { scratch.frame(raw, 400_001) }
      released.should eq([302_001])
      # A request for the previous capacity must allocate again. Never
      # dereference the result if the workspace still holds a stale slice.
      scratch.frame(raw, 302_001)
      scratch.clear
      released.should eq([302_001, 300_001, 302_001])
    end
  ensure
    CrystalClick::WidePartWriter.temporary_probe = nil
  end

  {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
    it "releases both buffers on a later mark fault and accepts another job" do
      with_parallel_insert do |parent, keys, values|
        released = [] of Int32
        CrystalClick::WidePartWriter.temporary_probe = ->(size : Int32) { released << size; nil }
        values[0] = "first" * 70_000
        values[8192] = "next" * 260_000
        seen = 0
        ParallelEncoder.parallel_probe = ->(lane : Symbol) {
          if lane == :strings
            seen += 1
            raise IO::Error.new("second payload fault") if seen == 2
          end
          nil
        }
        expect_raises(IO::Error, "second payload fault") { write_parallel_fixture(parent, keys, values) }
        Dir.children(parent).should be_empty
        released.size.should eq(3)
        released.clear
        ParallelEncoder.parallel_probe = nil
        retried = write_parallel_fixture(parent, keys, values)
        released.size.should eq(4)
        serial = CrystalClick::WidePartWriter.with_busy_string_worker do
          write_parallel_fixture(parent, keys, values, "serial")
        end
        Dir.children(retried).sort.should eq(Dir.children(serial).sort)
        Dir.children(serial).each do |file|
          File.read(File.join(retried, file)).should eq(File.read(File.join(serial, file)))
        end
      end
    ensure
      CrystalClick::WidePartWriter.temporary_probe = nil
    end
  {% end %}
end

describe "large String match frames" do
  it "uses less scratch on a compressible mark and reproduces the full encoder on overflow" do
    writer = CrystalClick::WidePartWriter
    released = [] of Int32
    writer.temporary_probe = ->(size : Int32) { released << size; nil }
    n = 1 << 20
    raw = Bytes.new(n) { |i| (i % 7).to_u8 }
    full = ParallelEncoder.encode_lz4_frame(raw).size
    writer.test_worker_scratch do |scratch|
      {0, 1, 2, 3}.each do |mode|
        # A random suffix fails the middle sample. Seed just that
        # sample to force overflow at the final literals, then add a
        # matching tail to force overflow inside a match sequence.
        Random.new(524_u64).random_bytes(raw[n // 8..]) if mode == 1
        raw[n // 2, 1024].fill(0x33_u8) if mode == 2
        raw[n * 3 // 4..].fill(0x55_u8) if mode == 3
        original = raw.dup
        expected = ParallelEncoder.encode_lz4_record_frame(raw, ParallelEncoder::LZ4Workspace.new)
        expected.size.should be > full // 2 unless mode == 0
        actual = ParallelEncoder.encode_lz4_record_frame(raw, scratch)
        actual.should eq(expected)
        CrystalClick::CompressedBlock.decode_all(actual).should eq(original)
        raw.should eq(original)
        scratch.clear
        case mode
        when 0 then released.should eq([full // 2])
        when 1 then released.should eq([full])
        else        released.should eq([full // 2, full])
        end
        released.clear
      end
    end
  ensure
    CrystalClick::WidePartWriter.temporary_probe = nil
  end

  it "rejects a large frame used as input before erasing or recycling it" do
    writer = CrystalClick::WidePartWriter
    released = [] of Int32
    writer.temporary_probe = ->(size : Int32) { released << size; nil }
    writer.test_worker_scratch do |scratch|
      raw = scratch.frame(Bytes.empty, 512 << 10)
      raw.size.times { |i| raw[i] = (i % 7).to_u8 }
      original = raw.dup
      expect_raises(ArgumentError, "LZ4 input overlaps frame scratch") do
        ParallelEncoder.encode_lz4_record_frame(raw, scratch)
      end
      released.should be_empty
      raw.should eq(original)
    end
    released.should eq([512 << 10])
  ensure
    CrystalClick::WidePartWriter.temporary_probe = nil
  end

  it "discards the first attempt before a failed retry and accepts a new mark" do
    writer = CrystalClick::WidePartWriter
    raw = Bytes.new(1 << 20, 0x7b_u8)
    Random.new(522_u64).random_bytes(raw[raw.size // 8..])
    raw[raw.size // 2, 1024].fill(0x33_u8)
    expected = ParallelEncoder.encode_lz4_record_frame(raw, ParallelEncoder::LZ4Workspace.new)
    released = [] of Int32
    writer.temporary_probe = ->(size : Int32) {
      released << size
      raise IO::Error.new("frame retry fault") if released.size == 1
      nil
    }
    writer.test_worker_scratch do |scratch|
      expect_raises(IO::Error, "frame retry fault") { ParallelEncoder.encode_lz4_record_frame(raw, scratch) }
      scratch.clear
      released.size.should eq(1)
      ParallelEncoder.encode_lz4_record_frame(raw, scratch).should eq(expected)
      scratch.clear
      released.size.should eq(3)
    end
  ensure
    CrystalClick::WidePartWriter.temporary_probe = nil
  end
end
