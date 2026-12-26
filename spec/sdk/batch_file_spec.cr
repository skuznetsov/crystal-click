require "file_utils"
require "spec"
require "../../src/crystal-click/formats"

private def s7_data
  io = IO::Memory.new
  writer = CrystalClick::Native::Writer.new(io)
  3.times { |i| writer.write(CrystalClick::Batch.new([CrystalClick::Column.uint64("id", [i.to_u64])])) }
  io.rewind
  io
end

describe CrystalClick::BatchFile do
  it "keeps the first two receipts but no final file on late corruption" do
    io = s7_data
    truncated = IO::Memory.new(io.to_slice[0...-1])
    target = File.tempname(".native")
    result = CrystalClick::BatchFile.write(target, CrystalClick::FileSource.new(truncated))
    result.published?.should be_false
    result.transfer.not_nil!.accepted_rows.should eq(2)
    result.transfer.not_nil!.source_error.should be_a(CrystalClick::Native::FormatError)
    File.exists?(target).should be_false
    truncated.closed?.should be_false
  end
end

private class S7PartialWrite < IO
  getter seen = 0

  def read(slice : Bytes) : NoReturn
    raise IO::Error.new("write only")
  end

  def write(slice : Bytes) : Nil
    @seen += slice.size
    # Even an exception resembling a codec preflight error can follow IO.
    raise CrystalClick::Native::LimitError.new("sink lost") if @seen > 8
  end
end

private class S7RacingSource < CrystalClick::BatchSource
  def initialize(@target : String)
  end

  protected def produce(& : CrystalClick::Batch, CrystalClick::BatchPosition -> Nil) : Nil
    yield CrystalClick::Batch.new([CrystalClick::Column.uint8("n", Bytes[1])]), CrystalClick::BatchPosition.new(0_u64)
    File.write(@target, "racing writer")
  end
end

module CrystalClick
  describe BatchFile do
    it "retains Native block offsets and RowBinary byte and row offsets from the current IO position" do
      input = s7_data
      output = IO::Memory.new
      output.write_byte(46_u8)
      source = FileSource.new(input, expected_rows: 3_u64)
      sink = IOSink.new(output, :row_binary)
      source.schema.should be_nil
      sink.schema.should be_nil
      result = Transfer.run(source, sink)
      result.success?.should be_true
      result.schema.should eq(sink.schema)
      result.source_complete?.should be_true
      size = input.size // 3
      result.receipts.map(&.position.byte_offset).should eq([0, size, size * 2])
      output.closed?.should be_false
      output.pos = 1
      rows = FileSource.new(output, :row_binary, schema: result.schema, batch_rows: 2)
      back = IO::Memory.new
      report = Transfer.run(rows, IOSink.new(back))
      report.success?.should be_true
      report.receipts.map(&.position.byte_offset).should eq([0, 16])
      report.receipts.map(&.position.source_row_offset).should eq([0, 2])
      report.receipts.map(&.rows).should eq([2, 1])
      back.rewind
      batches = Native::Reader.new(back).to_a
      batches.map(&.row_count).should eq([2, 1])
      batches[0][0][1].should eq(1_u64)
      batches[1][0][0].should eq(2_u64)
    end

    it "distinguishes unavailable headers, declared empty streams and mismatches" do
      schema = Schema.new([Field.new("x", ColumnType::UInt8)])
      expect_raises(ArgumentError) { FileSource.new(IO::Memory.new, :row_binary) }
      expect_raises(ArgumentError) { FileSource.new(IO::Memory.new, batch_rows: 0) }
      empty = FileSource.new(IO::Memory.new)
      Transfer.run(empty, IOSink.new(IO::Memory.new)).source_error.should be_a(TransferError)
      loose = Transfer.run(FileSource.new(IO::Memory.new), IOSink.new(IO::Memory.new), strict: false)
      loose.success?.should be_true
      loose.schema.should be_nil
      expected = FileSource.new(IO::Memory.new, schema: schema)
      Transfer.run(expected, IOSink.new(IO::Memory.new), strict: false).source_error.should be_a(TransferError)
      mismatch = FileSource.new(s7_data, schema: schema)
      Transfer.run(mismatch, IOSink.new(IO::Memory.new)).source_error.should be_a(TransferError)
      input = FileSource.new(IO::Memory.new, :row_binary, schema: schema)
      wrong = IOSink.new(IO::Memory.new, schema: Schema.new([Field.new("y", ColumnType::UInt8)]))
      mismatch_result = Transfer.run(input, wrong)
      mismatch_result.sink_error.should be_a(TransferError)
      mismatch_result.receipts.should be_empty
      # An incompatible declared schema is refused before consumption.
      ok = Transfer.run(input, IOSink.new(IO::Memory.new, schema: schema))
      ok.success?.should be_true
      ok.receipts.should be_empty
      ok.schema.should eq(schema)
      late = Transfer.run(FileSource.new(s7_data), wrong)
      late.receipts.first.receipt.status.rejected?.should be_true
      late.accepted_rows.should eq(0)
    end

    it "bounds rows on either side even when truncation ends at a record boundary" do
      [2_u64, 4_u64].each do |expected|
        report = Transfer.run(FileSource.new(s7_data, expected_rows: expected), IOSink.new(IO::Memory.new))
        report.success?.should be_false
        report.accepted_rows.should eq(Math.min(3_u64, expected))
        report.source_error.should be_a(TransferError)
        report.sink_error.should be_nil
      end
    end

    it "preserves a schema-only Native result and a zero-byte RowBinary file" do
      root = File.tempname("empty-transfers")
      Dir.mkdir(root)
      begin
        schema = Schema.new([Field.new("s", :nullable_string), Field.new("m", ColumnType::MapStringUInt64)])
        input = FileSource.new(IO::Memory.new, :row_binary, schema: schema)
        path = Path[root] / "empty.native"
        result = BatchFile.write(path, input)
        result.published?.should be_true
        result.error.should be_nil
        result.cleanup_error.should be_nil
        result.transfer.not_nil!.receipts.should be_empty
        File.open(path) { |file| Native::Reader.new(file).to_a.map(&.schema).should eq([schema]) }
        target = Path[root] / "empty.bin"
        rb = BatchFile.write(target, FileSource.new(path), :row_binary)
        rb.published?.should be_true
        File.size(target).should eq(0)
        rb.transfer.not_nil!.schema.should eq(schema)
        failed = BatchFile.write(Path[root] / "small", FileSource.new(path), limits: Native::Limits.new(max_columns: 1))
        failed.published?.should be_false
        failed.error.should be_a(Native::LimitError)
        Dir.children(root).sort.should eq(["empty.bin", "empty.native"])
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "refuses existing names and never replaces a file created during the scan" do
      root = File.tempname("exclusive-transfer")
      Dir.mkdir(root)
      begin
        target = File.join(root, "result")
        failed = BatchFile.write(target, S7RacingSource.new(target))
        failed.transfer.not_nil!.success?.should be_true
        failed.published?.should be_false
        failed.error.should be_a(File::Error)
        File.read(target).should eq("racing writer")
        source = FileSource.new(s7_data)
        before = BatchFile.write(target, source)
        before.transfer.should be_nil
        before.error.should be_a(TransferError)
        source.schema.should be_nil
        link = File.join(root, "link")
        File.symlink(File.join(root, "missing"), link)
        BatchFile.write(link, source).published?.should be_false
        File.symlink?(link).should be_true
        Dir.children(root).sort.should eq(["link", "result"])
        BatchFile.write(File.join(root, "fresh"), source).published?.should be_true
        File.read(target).should eq("racing writer")
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "rejects invalid batches without writing, and retires a sink after an interrupted write" do
      output = S7PartialWrite.new
      sink = IOSink.new(output, :row_binary, limits: Native::Limits.new(max_rows: 1))
      oversized = Batch.new([Column.uint8("unused", Bytes[1, 2])])
      sink.accept(oversized).status.rejected?.should be_true
      output.seen.should eq(0)
      sink.schema.should be_nil
      report = Transfer.run(FileSource.new(s7_data), sink)
      report.accepted_rows.should eq(1)
      report.sink_error.should be_a(Native::LimitError)
      report.source_error.should be_nil
      report.receipts.last.receipt.status.unknown?.should be_true
      report.source_complete?.should be_false
      sink.accept(oversized).status.rejected?.should be_true
      output.seen.should eq(16)
      native = IOSink.new(IO::Memory.new)
      native.accept(oversized).accepted?.should be_true
      native.accept(Batch.new([Column.uint8("other", Bytes[1])])).status.rejected?.should be_true
    end
  end
end

module CrystalClick
  describe BatchFormat do
    it "refuses an unknown representation before opening or publishing an empty stream" do
      unknown = BatchFormat.new(99)
      expect_raises(ArgumentError) { FileSource.new("absent", unknown) }
      expect_raises(ArgumentError) { IOSink.new(IO::Memory.new, unknown) }
      schema = Schema.new([Field.new("id", ColumnType::UInt64)])
      source = FileSource.new(IO::Memory.new, :row_binary, schema: schema)
      root = File.tempname("invalid-format")
      Dir.mkdir(root)
      begin
        result = BatchFile.write(File.join(root, "out"), source, unknown)
        result.published?.should be_false
        result.error.should be_a(ArgumentError)
        result.transfer.should be_nil
        Dir.children(root).should be_empty
        Transfer.run(source, IOSink.new(IO::Memory.new)).success?.should be_true
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end
end
