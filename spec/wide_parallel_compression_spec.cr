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
