require "spec"
require "file_utils"
require "../../src/crystal-click/storage"

{% if flag?(:darwin) || (flag?(:linux) && flag?(:gnu)) %}
  private def with_embedded_batch_table(&)
    parent = File.tempname("crystal-click-embedded-batch")
    Dir.mkdir(parent)
    begin
      yield parent
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  private def string_batch(keys : Array(UInt64), values : Array(String)) : CrystalClick::Batch
    CrystalClick::Batch.new([CrystalClick::Column.uint64("pk", keys), CrystalClick::Column.string("value", values)])
  end

  # Read directly through the storage owner, bypassing both batch adapters.
  private def read_embedded_strings(table : CrystalClick::EmbeddedMergeTreeTable) : Array({UInt64, String})
    result = [] of {UInt64, String}
    table.with_part_paths do |paths|
      unless paths.empty?
        reader = CrystalClick::WidePartTable.open_selected_typed(paths, ["pk", "value"])
        reader.scan_typed(2) do |view|
          keys = view.values_for("pk", UInt64)
          values = view.strings_for("value")
          keys.size.times { |i| result << {keys[i], values[i]} }
        end
      end
    end
    result
  end

  private class RejectSecondEmbeddedSink < CrystalClick::BatchSink
    def initialize(@downstream : CrystalClick::EmbeddedSink)
      @attempts = 0
    end

    def accept(batch : CrystalClick::Batch) : CrystalClick::BatchReceipt
      @attempts += 1
      return CrystalClick::BatchReceipt.new(:rejected, error: Exception.new("injected failure")) if @attempts == 2
      @downstream.accept(batch)
    end
  end

  describe CrystalClick::EmbeddedSource do
    it "copies batches, retains offsets across parts and marks, and transfers to a separate table" do
      with_embedded_batch_table do |parent|
        source_table = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "source"), "pk", "value")
        target = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "target"), "pk", "value")
        sink = CrystalClick::EmbeddedSink.new(target, rows_per_mark: 2)
        first = string_batch([1_u64, 2_u64, 2_u64], ["", "a\0b", "é"])
        second = string_batch([7_u64, UInt64::MAX], ["last", "\xff"])
        sink_on_source = CrystalClick::EmbeddedSink.new(source_table, rows_per_mark: 2)
        sink_on_source.accept(first).status.should eq(CrystalClick::BatchStatus::Published)
        sink_on_source.accept(second).status.should eq(CrystalClick::BatchStatus::Published)
        source = CrystalClick::EmbeddedSource.new(source_table, batch_rows: 1)
        retained = [] of CrystalClick::Batch
        positions = [] of CrystalClick::BatchPosition
        source.each do |batch, position|
          retained << batch
          positions << position
        end
        positions.map(&.source_row_offset).should eq([0_u64, 1_u64, 2_u64, 3_u64, 4_u64])
        positions.map(&.part_index).should eq([0, 0, 0, 1, 1])
        positions.map(&.mark_index).should eq([0, 0, 1, 0, 0])
        positions.map(&.mark_row_offset).should eq([0_u64, 1_u64, 0_u64, 0_u64, 1_u64])
        positions.map(&.part_row_offset).should eq([0_u64, 1_u64, 2_u64, 0_u64, 1_u64])
        retained.map { |b| {b[0][0].as(UInt64), b[1][0].as(String)} }.should eq(
          [{1_u64, ""}, {2_u64, "a\0b"}, {2_u64, "é"}, {7_u64, "last"}, {UInt64::MAX, "\xff"}])
        expect_raises(CrystalClick::TransferError) { source.each { |_, _| } }

        report = CrystalClick::Transfer.run(CrystalClick::EmbeddedSource.new(source_table, batch_rows: 2), sink)
        report.success?.should be_true
        report.accepted_rows.should eq(5_u64)
        report.receipts.all? { |attempt| attempt.receipt.status.published? && !attempt.receipt.reference.nil? }.should be_true
        read_embedded_strings(target).should eq([{1_u64, ""}, {2_u64, "a\0b"}, {2_u64, "é"}, {7_u64, "last"}, {UInt64::MAX, "\xff"}])
      end
    end

    it "refuses same-table writes from a callback through another handle without deadlocking" do
      with_embedded_batch_table do |parent|
        root = File.join(parent, "table")
        table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
        CrystalClick::EmbeddedSink.new(table).accept(string_batch([1_u64], ["one"])).status.published?.should be_true
        reopened = CrystalClick::EmbeddedMergeTreeTable.open(root)
        report = CrystalClick::Transfer.run(CrystalClick::EmbeddedSource.new(table), CrystalClick::EmbeddedSink.new(reopened))
        report.success?.should be_false
        report.receipts.first.receipt.status.rejected?.should be_true
        read_embedded_strings(table).should eq([{1_u64, "one"}])
        CrystalClick::EmbeddedSink.new(reopened).accept(string_batch([2_u64], ["two"])).status.published?.should be_true
      end
    end

    it "reports partial publication and rejects invalid input before modifying the table" do
      with_embedded_batch_table do |parent|
        table = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "table"), "pk", "value")
        sink = CrystalClick::EmbeddedSink.new(table)
        sink.accept(string_batch([2_u64, 1_u64], ["b", "a"])).status.rejected?.should be_true
        sink.accept(string_batch([] of UInt64, [] of String)).status.rejected?.should be_true
        wrong = CrystalClick::Batch.new([CrystalClick::Column.uint64("other", [1_u64])])
        sink.accept(wrong).status.rejected?.should be_true
        table.part_paths.should be_empty
        sink.accept(string_batch([1_u64, 1_u64], ["a", "b"])).status.published?.should be_true
        # Simulate a storage failure discovered at the insert boundary.
        Dir.mkdir(File.join(parent, "table", "committed", "invalid"))
        failed = sink.accept(string_batch([2_u64], ["c"]))
        failed.status.unknown?.should be_true
        failed.error.should_not be_nil
        failed.reference.should be_nil
        Dir.delete(File.join(parent, "table", "committed", "invalid"))
        read_embedded_strings(table).should eq([{1_u64, "a"}, {1_u64, "b"}])
      end
    end

    it "propagates corruption after an earlier batch and retains the earlier receipt" do
      with_embedded_batch_table do |parent|
        root = File.join(parent, "source")
        source = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
        sink = CrystalClick::EmbeddedSink.new(source, rows_per_mark: 1)
        sink.accept(string_batch([1_u64], ["first"])).status.published?.should be_true
        second = sink.accept(string_batch([2_u64], ["second"])).reference.not_nil!
        destination = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "target"), "pk", "value")
        downstream = CrystalClick::EmbeddedSink.new(destination)
        # Corrupt a frame in the second part without changing its length.
        path = File.join(root, "parts", second, "#{CrystalClick::StreamName.hash("pk")}.bin")
        bytes = File.read(path).to_slice.dup
        bytes[0] ^= 0xff_u8
        File.write(path, bytes)
        File.read(path).to_slice[0].should eq(bytes[0])
        report = CrystalClick::Transfer.run(CrystalClick::EmbeddedSource.new(source, batch_rows: 1), downstream)
        report.success?.should be_false
        report.source_error.should_not be_nil
        report.accepted_rows.should eq(1_u64)
        report.receipts.size.should eq(1)
        read_embedded_strings(destination).should eq([{1_u64, "first"}])
      end
    end

    it "stops after a failing sink and preserves the published prefix" do
      with_embedded_batch_table do |parent|
        source = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "source"), "pk", "value")
        target = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "target"), "pk", "value")
        input = string_batch([1_u64, 2_u64, 3_u64], ["a", "b", "c"])
        CrystalClick::EmbeddedSink.new(source).accept(input).status.published?.should be_true
        sink = RejectSecondEmbeddedSink.new(CrystalClick::EmbeddedSink.new(target))
        report = CrystalClick::Transfer.run(CrystalClick::EmbeddedSource.new(source, batch_rows: 1), sink)
        report.success?.should be_false
        report.accepted_rows.should eq(1_u64)
        report.receipts.map(&.receipt.status).should eq([CrystalClick::BatchStatus::Published, CrystalClick::BatchStatus::Rejected])
        read_embedded_strings(target).should eq([{1_u64, "a"}])
      end
    end

    it "round-trips exact declared JSON scalar paths without coercion" do
      with_embedded_batch_table do |parent|
        paths = [{"kind", "String"}, {"size", "UInt64"}, {"signed", "Int64"}, {"ratio", "Float32"}]
        table = CrystalClick::EmbeddedMergeTreeTable.create_json(File.join(parent, "json"), "pk", "record", paths)
        batch = CrystalClick::Batch.new([
          CrystalClick::Column.uint64("pk", [3_u64, 4_u64]),
          CrystalClick::Column.string("record.kind", ["a\0b", ""]),
          CrystalClick::Column.float32("record.ratio", [1.25_f32, -0.0_f32]),
          CrystalClick::Column.int64("record.signed", [-5_i64, Int64::MIN]),
          CrystalClick::Column.uint64("record.size", [UInt64::MAX, 0_u64]),
        ])
        sink = CrystalClick::EmbeddedSink.new(table, rows_per_mark: 1)
        sink.accept(batch).status.published?.should be_true
        seen = [] of CrystalClick::Batch
        CrystalClick::EmbeddedSource.new(table, batch_rows: 1).each { |b, _| seen << b }
        seen.size.should eq(2)
        seen[0]["record.kind"][0].should eq("a\0b")
        seen[0]["record.ratio"][0].should eq(1.25_f32)
        seen[1]["record.signed"][0].should eq(Int64::MIN)
        seen[0]["record.size"][0].should eq(UInt64::MAX)
        # Independent physical readback checks the selected typed streams.
        table.with_part_paths do |part_paths|
          reader = CrystalClick::WidePartTable.open_selected_typed(part_paths, ["pk", "record.kind", "record.ratio", "record.signed", "record.size"])
          actual = [] of {UInt64, String, Float32, Int64, UInt64}
          reader.scan_typed(2) do |view|
            keys = view.values_for("pk", UInt64)
            kinds = view.strings_for("record.kind")
            ratios = view.values_for("record.ratio", Float32)
            signed = view.values_for("record.signed", Int64)
            sizes = view.values_for("record.size", UInt64)
            keys.size.times { |i| actual << {keys[i], kinds[i], ratios[i], signed[i], sizes[i]} }
          end
          actual.should eq([{3_u64, "a\0b", 1.25_f32, -5_i64, UInt64::MAX}, {4_u64, "", -0.0_f32, Int64::MIN, 0_u64}])
        end
      end
    end
  end
{% end %}
