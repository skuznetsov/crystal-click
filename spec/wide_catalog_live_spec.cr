require "./spec_helper"

describe "live reads through a warm WidePart catalog" do
  it "checks the current data frame after an in-place edit with restored mtime" do
    root = File.tempname("crystal-click-catalog-frame-")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      table.insert(Slice[1_u64], Slice["live"])
      part = table.part_paths.first
      file = File.join(part, CrystalClick::StreamName.hash("v") + ".bin")
      info = File.info(file)
      read = -> {
        result = [] of String
        table.scan_typed(["pk", "v"]) { |batch| result.concat(batch.strings_for("v").to_a) }
        result
      }
      read.call.should eq(["live"])
      original = File.read(file)
      File.open(file, "r+b") do |io|
        io.seek(CrystalClick::CompressedBlock::CHECKSUM_SIZE.to_i64)
        io.write_byte(0_u8)
      end
      File.utime(info.modification_time, info.modification_time, file)
      File.info(file).same_file?(info).should be_true
      File.size(file).should eq(info.size)
      expect_raises(CrystalClick::Error) { read.call }
      File.write(file, original)
      File.utime(info.modification_time, info.modification_time, file)
      read.call.should eq(["live"])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  {% if flag?(:unix) && !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
    it "keeps a batch live while another thread scans the same warm handle" do
      root = File.tempname("crystal-click-catalog-threads-")
      begin
        writer = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
        writer.insert(Slice[1_u64, 2_u64], Slice["one", "two"], rows_per_mark: 1)
        table = CrystalClick::EmbeddedMergeTreeTable.open(root)
        results = [] of String
        done = Channel(Exception?).new(1)
        table.scan_typed(["pk", "v"]) do |batch|
          next unless batch.values_for("pk", UInt64)[0] == 1
          saved = batch.string_view_for("v")
          # The scan can resume on a different thread after file I/O.
          callback_thread = Thread.current
          worker = Fiber::ExecutionContext::Isolated.new("warm catalog scan") do
            begin
              raise "expected another thread" if Thread.current == callback_thread
              table.scan_typed(["pk", "v"]) { |other| results.concat(other.strings_for("v").to_a) }
              done.send(nil)
            rescue ex
              done.send(ex)
            end
          end
          select
          when error = done.receive
            worker.wait
            raise error if error
          when timeout(10.seconds)
            fail "second scan blocked during a live callback"
          end
          saved[0].bytes_equal?("one".to_slice).should be_true
        end
        results.should eq(["one", "two"])
      ensure
        FileUtils.rm_rf(root)
      end
    end
  {% end %}
end
