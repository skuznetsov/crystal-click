require "./spec_helper"

# Observe real frames without giving the production worker a testing API.
class CrystalClick::PartWriterInfrastructure::StreamEncoding
  class_property merge_pair_probe : Proc(Bytes, Nil)?

  def self.encode_lz4_record_frame(raw : Bytes, workspace : LZ4Workspace) : Bytes
    merge_pair_probe.try &.call(raw)
    previous_def
  end
end

private alias MergePairEncoding = CrystalClick::PartWriterInfrastructure::StreamEncoding

private def with_merge_pair(first = 32768, second = 32768, source_rows = 9, &)
  root = File.tempname("wide-merge-pair")
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    names = Array.new(4) do |part|
      keys = Slice(UInt64).new(9) { |row| ((row * 4 + part) // 2).to_u64 }
      values = Slice(String).new(9) do |row|
        key = row * 4 + part
        String.new(Bytes.new(key < 20 ? first : second) { |i| ((key * 3 + i) % 256).to_u8 })
      end
      table.insert(keys, values, rows_per_mark: source_rows)
    end
    yield table, names, root
  ensure
    MergePairEncoding.merge_pair_probe = nil
    FileUtils.rm_rf(root)
  end
end

describe "Wide merge String tail admission" do
  it "merges two exact lower-bound marks through the heap and the serial build" do
    [2, 8, 16].each do |count|
      root = File.tempname("wide-merge-exact-tail")
      begin
        table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
        names = Array.new(count) do |part|
          keys = Slice(UInt64).new(32 // count) { |i| (i * count + part).to_u64 }
          values = Slice(String).new(keys.size) { |i| (65 + keys[i].to_i).chr.to_s * 32768 }
          table.insert(keys, values)
        end
        caller = Fiber.current
        jobs = Atomic(Int32).new(0)
        MergePairEncoding.merge_pair_probe = ->(_raw : Bytes) {
          jobs.add(1) unless Fiber.current == caller
          nil
        }
        table.merge_parts(names, rows_per_mark: 16).should eq("all_1_#{count}_1")
        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          jobs.get.should eq(0)
        {% elsif flag?(:linux) %}
          jobs.get.should eq(Crystal::System.effective_cpu_count >= 2 ? 1 : 0)
        {% else %}
          jobs.get.should eq(1)
        {% end %}
      ensure
        MergePairEncoding.merge_pair_probe = nil
        FileUtils.rm_rf(root)
      end
    end
  end
end

{% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  class CrystalClick::WideMergeSink
    class_property close_merge_payload_at : Int32?

    private def emit_values(value_raw : Bytes, rows : UInt64, encoded : Bytes? = nil) : Nil
      if encoded && MergePairEncoding.merge_pair_probe
        # The worker has returned its borrowed frame and released its lease.
        GC.collect
        if CrystalClick::WideMergeSink.close_merge_payload_at == (@value_data_size.zero? ? 1 : 2)
          value_data_file.close
        end
      end
      previous_def
    end
  end

  module CrystalClick::WidePartWriter
    def self.with_merge_worker_busy(&)
      raise "worker already leased" unless @@string_worker_busy.compare_and_set(0, 1)[1]
      begin
        yield
      ensure
        @@string_worker_busy.set(0)
      end
    end
  end

  private def merged_pair_files(rows, serial)
    with_merge_pair(48_000, 48_000) do |table, names, root|
      caller = Fiber.current
      jobs = Atomic(Int32).new(0)
      MergePairEncoding.merge_pair_probe = ->(_raw : Bytes) {
        if Fiber.current != caller
          jobs.add(1)
          GC.collect
        end
        nil
      }
      name = if serial
               CrystalClick::WidePartWriter.with_merge_worker_busy { table.merge_parts(names, rows_per_mark: rows) }
             else
               table.merge_parts(names, rows_per_mark: rows)
             end
      jobs.get.should eq(serial ? 0 : 1)
      dir = File.join(root, "parts", name)
      Dir.children(dir).sort.map { |file| {file, File.read(File.join(dir, file))} }
    end
  end

  {% if flag?(:linux) %}
    parallel = Crystal::System.effective_cpu_count >= 2
  {% else %}
    parallel = true
  {% end %}
  if parallel
    describe "parallel Wide merge payloads" do
      it "encodes a full mark and its short tail concurrently" do
        with_merge_pair do |table, names, _|
          caller = Fiber.current
          started = Channel(Nil).new(1)
          resume = Channel(Nil).new(1)
          MergePairEncoding.merge_pair_probe = ->(raw : Bytes) {
            if Fiber.current == caller
              select
              when started.receive
                resume.send(nil)
              when timeout(3.seconds)
                raise "no overlapping String frame"
              end
            else
              started.send(nil)
              select
              when resume.receive
              when timeout(3.seconds)
                raise "caller did not encode a peer frame"
              end
            end
            nil
          }
          table.merge_parts(names, rows_per_mark: 20).should eq("all_1_4_1")
        end
      end

      it "matches the serial tree for ties, binary strings, full and short tails, including a preceding mark" do
        [18, 20, 12].each do |rows|
          merged_pair_files(rows, false).should eq(merged_pair_files(rows, true))
        end
      end

      it "keeps small, empty, literal-only, incomplete-source and single-output cases serial" do
        [{32_768, 32_767, 9, 20}, {32_768, 0, 9, 20}, {0, 32_768, 9, 20},
         {209_716, 32_768, 9, 20}, {32_768, 262_145, 9, 20},
         {32_768, 32_768, 8, 20}, {32_768, 32_768, 9, 36}].each do |first, second, source, output|
          with_merge_pair(first, second, source) do |table, names, _|
            caller = Fiber.current
            MergePairEncoding.merge_pair_probe = ->(_raw : Bytes) {
              raise "unexpected String worker" unless Fiber.current == caller
              nil
            }
            table.merge_parts(names, rows_per_mark: output).should eq("all_1_4_1")
          end
        end
      end

      it "discards the stage if either ordered payload write fails" do
        [1, 2].each do |which|
          with_merge_pair do |table, names, root|
            MergePairEncoding.merge_pair_probe = ->(_raw : Bytes) { nil }
            begin
              CrystalClick::WideMergeSink.close_merge_payload_at = which
              expect_raises(IO::Error) { table.merge_parts(names, rows_per_mark: 20) }
            ensure
              CrystalClick::WideMergeSink.close_merge_payload_at = nil
            end
            Dir.children(File.join(root, "parts")).sort.should eq(names)
            Dir.children(File.join(root, "committed")).sort.should eq(names)
            table.merge_parts(names, rows_per_mark: 20).should eq("all_1_4_1")
          end
        end
      end

      it "drains once, prefers the earlier failure, aborts publication and releases the lease" do
        [:worker, :caller, :both].each do |fault|
          with_merge_pair do |table, names, root|
            caller = Fiber.current
            jobs = Atomic(Int32).new(0)
            attempts = Atomic(Int32).new(0)
            MergePairEncoding.merge_pair_probe = ->(_raw : Bytes) {
              if Fiber.current == caller
                attempts.add(1)
                raise IO::Error.new("last frame") unless fault == :worker
              else
                jobs.add(1)
                raise IO::Error.new("first frame") unless fault == :caller
              end
              nil
            }
            expect_raises(IO::Error, fault == :caller ? "last frame" : "first frame") do
              table.merge_parts(names, rows_per_mark: 20)
            end
            attempts.get.should eq(1)
            jobs.get.should eq(1)
            Dir.children(File.join(root, "parts")).sort.should eq(names)
            Dir.children(File.join(root, "committed")).sort.should eq(names)
            MergePairEncoding.merge_pair_probe = ->(_raw : Bytes) {
              jobs.add(1) unless Fiber.current == caller
              nil
            }
            table.merge_parts(names, rows_per_mark: 20).should eq("all_1_4_1")
            jobs.get.should eq(2)
          end
        end
      end
    end
  end
{% end %}
