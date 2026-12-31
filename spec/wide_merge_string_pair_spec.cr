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
  class CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace
    class_property merge_frame_capacity : Proc(Int32, Nil)?

    def frame(raw : Bytes, size : Int32) : Bytes
      CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.merge_frame_capacity.try &.call(size)
      previous_def
    end
  end

  # Observe only the isolated encoder during the actual merge. A busy
  # worker or an unintended serial fallback would leave sizes empty.
  private def observe_merge_frames(&) : Tuple(String, Array(Int32))
    caller = Fiber.current
    sizes = [] of Int32
    MergePairEncoding::LZ4Workspace.merge_frame_capacity = ->(size : Int32) {
      sizes << size unless Fiber.current == caller
      nil
    }
    {yield, sizes}
  ensure
    MergePairEncoding::LZ4Workspace.merge_frame_capacity = nil
  end

  private def merge_frame_capacities(prefix : Bytes?, raw : Bytes, last = Bytes.new(512 << 10, 7_u8)) : Array(Int32)
    root = File.tempname("wide-merge-capacity")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      marks = [raw, last]
      marks.unshift(prefix) if prefix
      names = marks.map_with_index do |bytes, i|
        table.insert(Slice[i.to_u64], Slice[String.new(bytes)])
      end
      part, sizes = observe_merge_frames { table.merge_parts(names, rows_per_mark: 1) }
      GC.collect
      expected = IO::Memory.new
      marks.each do |bytes|
        expected.write(MergePairEncoding.encode_lz4_record_frame(bytes, MergePairEncoding::LZ4Workspace.new))
      end
      path = File.join(root, "parts", part, CrystalClick::StreamName.hash("v") + ".bin")
      File.read(path).to_slice.should eq(expected.to_slice)
      sizes
    ensure
      FileUtils.rm_rf(root)
    end
  end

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
      it "allows reordering to inflate the emitted prefix beyond all source files" do
        root = File.tempname("wide-merge-interleaved")
        begin
          table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
          block_size = 32768
          seed = Random.new(615_u64)
          values = Array.new(4) do
            chunk = Bytes.new(block_size)
            seed.random_bytes(chunk[0, 8192])
            String.new(chunk)
          end
          tail = "z" * block_size
          names = Array.new(4) do |part|
            keys = Slice(UInt64).new(12) { |i| (i * 4 + part).to_u64 }
            rows = Slice(String).new(12) { |i| i < 4 ? values[part] : tail }
            table.insert(keys, rows)
          end
          file = CrystalClick::StreamName.hash("v") + ".bin"
          inputs = names.sum { |name| File.size(File.join(root, "parts", name, file)) }
          prefix = (values.join * 4).to_slice
          workspace = MergePairEncoding::LZ4Workspace.new
          encoded = MergePairEncoding.encode_lz4_record_frame(prefix, workspace)
          encoded.size.should be > inputs
          encoded.size.should be <= prefix.size // 2
          expected = IO::Memory.new
          expected.write(encoded)
          2.times { expected.write(MergePairEncoding.encode_lz4_record_frame((tail * 16).to_slice, workspace)) }
          name, sizes = observe_merge_frames { table.merge_parts(names, rows_per_mark: 16) }
          full = MergePairEncoding.encode_lz4_frame(prefix).size
          {% if flag?(:linux) %}
            sizes.should eq([full // 2])
          {% else %}
            sizes.should eq([full])
          {% end %}
          File.read(File.join(root, "parts", name, file)).to_slice.should eq(expected.to_slice)
        ensure
          FileUtils.rm_rf(root)
        end
      end

      it "uses full capacity without a substantial compressible prefix" do
        raw = Bytes.new(512 << 10) { |i| (i % 7).to_u8 }
        full = MergePairEncoding.encode_lz4_frame(raw).size
        merge_frame_capacities(nil, raw).should eq([full])
        merge_frame_capacities(raw[0, raw.size - 1], raw).should eq([full])
        random = Bytes.new(raw.size)
        Random.new(524_u64).random_bytes(random)
        merge_frame_capacities(random, raw).should eq([full])
      end

      it "preserves exact serial bytes with the platform capacity policy and either overflow" do
        raw = Bytes.new(512 << 10) { |i| (i % 7).to_u8 }
        full = MergePairEncoding.encode_lz4_frame(raw).size
        prefix = raw.dup
        {% if flag?(:linux) %}
          merge_frame_capacities(prefix, raw).should eq([full // 2])
          # A random suffix defeats the middle sample. A small island of
          # matches fools it and forces overflow at the last literals, then
          # an additional matching tail forces overflow inside a sequence.
          Random.new(524_u64).random_bytes(raw[raw.size // 8..])
          merge_frame_capacities(prefix, raw).should eq([full])
          raw[raw.size // 2, 1024].fill(0x33_u8)
          merge_frame_capacities(prefix, raw).should eq([full // 2, full])
          # Same prefix and first job, but a poorly compressed last
          # mark makes the pair unlikely to fit in half the raw size.
          merge_frame_capacities(prefix, raw, raw.dup).should eq([full])
          raw[raw.size * 3 // 4..].fill(0x55_u8)
          merge_frame_capacities(prefix, raw).should eq([full // 2, full])
        {% else %}
          merge_frame_capacities(prefix, raw).should eq([full])
        {% end %}
      end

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
