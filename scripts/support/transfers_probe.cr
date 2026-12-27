require "../../src/crystal-click/client"
require "../../src/crystal-click/storage"

include CrystalClick

private def check(ok : Bool, message : String) : Nil
  raise message unless ok
end

private def successful(result : TransferReport, count : UInt64) : Nil
  raise result.source_error.not_nil! if result.source_error
  raise result.sink_error.not_nil! if result.sink_error
  check(result.success? && result.accepted_rows == count, "transfer lost rows")
end

private def inserted(result : TransferReport, count : UInt64) : Nil
  successful(result, count)
  ids = result.receipts.map do |entry|
    receipt = entry.receipt.as(InsertBatchReceipt)
    check(receipt.status.confirmed? && receipt.insert.confirmed? && receipt.insert.rows == entry.rows, "missing acknowledgement")
    receipt.reference.not_nil!
  end
  check(ids.uniq.size == ids.size, "reused INSERT identity")
end

private def file_result(export : FileExport, count : UInt64) : TransferReport
  raise export.error.not_nil! if export.error
  check(export.published? && !export.cleanup_error, "file publication failed")
  report = export.transfer.not_nil!
  successful(report, count)
  report
end

private def fault(port : Int32) : Nil
  Client.open(host: "127.0.0.1", port: port, query_timeout: 20.seconds) do |db|
    data = IO::Memory.new
    data.write_bytes(22_u64, IO::ByteFormat::LittleEndian)
    data.write_bytes(23_u64, IO::ByteFormat::LittleEndian)
    data.rewind
    schema = Schema.new([Field.new("s5_fault_value", ColumnType::UInt64)])
    source = FileSource.new(data, :row_binary, schema: schema, batch_rows: 1)
    report = Transfer.run(source, InsertSink.new(db, "s5_fault_after", ack: :sync))
    check(!report.success? && !report.source_complete? && report.source_error.nil?, "lost reply classification")
    check(report.accepted_rows == 0 && report.receipts.size == 1 && data.pos == 8, "read past uncertain write")
    receipt = report.receipts.first.receipt.as(InsertBatchReceipt)
    check(receipt.status.unknown? && receipt.insert.unknown?, "lost reply promoted")
    puts receipt.reference.not_nil!
  end
end

private def check_embedded(db : Client, root : String) : Nil
  {% if flag?(:darwin) || (flag?(:linux) && flag?(:gnu)) %}
    table = EmbeddedMergeTreeTable.create(File.join(root, "embedded"), "id", "payload")
    query = QuerySource.new(db, "SELECT number AS id, concat('v', toString(number)) AS payload " \
                                "FROM numbers(7) SETTINGS max_block_size=2, max_threads=1")
    write = Transfer.run(query, EmbeddedSink.new(table, rows_per_mark: 1))
    successful(write, 7_u64)
    check(write.receipts.size > 1 && write.receipts.all?(&.receipt.status.published?), "part publication evidence")
    reopened = EmbeddedMergeTreeTable.open(File.join(root, "embedded"))
    read = Transfer.run(EmbeddedSource.new(reopened, 1), InsertSink.new(db, "s7_embedded", ack: :sync))
    inserted(read, 7_u64)
    read.receipts.each_with_index do |attempt, i|
      at = attempt.position
      check(at.source_row_offset == i && !at.mark_index.nil? && at.mark_row_offset == 0, "lost embedded provenance")
    end
  {% end %}
end

private def normal(port : Int32, tls : Int32, ca : String, http : Int32, root : String) : Nil
  Client.open(host: "localhost", port: tls, tls: true, ca_file: ca, pool_size: 2) do |db|
    note = "if(number % 2 = 0, NULL, concat('b', unhex('00FF')))"
    version = db.scalar("SELECT version()", as: String)
    if {"27.1.1.2331", "27.1.1.2336", "27.1.1.2343"}.includes?(version)
      # Keep the original inference visible even though the positive transfer
      # needs an explicit projection to the admitted destination type.
      inferred = db.scalar("SELECT toTypeName(#{note}) FROM numbers(1)", as: String)
      check(inferred == "LowCardinality(Nullable(String))", "unexpected note type #{inferred}")
      begin
        db.query("SELECT #{note} AS note FROM numbers(7)") { raise "unsupported note delivered" }
        raise "unexpected LowCardinality success"
      rescue ex : QueryError
        check(ex.cause.is_a?(UnsupportedFormatError) && ex.outcome.delivered_rows == 0, "wrong LowCardinality rejection")
      end
      note = "CAST(#{note} AS Nullable(String))"
    end
    request = db.request("SELECT number AS id, #{note} AS note, " \
                         "if(number % 3 = 0, [], [number, number+10]) AS items, map('k',number,'k',number+1) AS attrs " \
                         "FROM numbers({n:UInt64}) SETTINGS max_threads=1, max_block_size=2", params: {n: 7_u64})
    query = QuerySource.new(db, request)
    native = File.join(root, "result.native")
    rows = File.join(root, "result.bin")
    export = file_result(BatchFile.write(native, query), 7_u64)
    check(export.receipts.size > 1 && query.outcome.not_nil!.succeeded?, "SELECT did not stream")
    id = query.outcome.not_nil!.operation_id
    duplicate = Transfer.run(query, IOSink.new(IO::Memory.new))
    check(duplicate.source_error.is_a?(TransferError) && query.outcome.not_nil!.operation_id == id, "SELECT replay")
    schema = export.schema.not_nil!
    file_result(BatchFile.write(rows, FileSource.new(native, schema: schema), :row_binary), 7_u64)
    source = FileSource.new(rows, :row_binary, schema: schema, batch_rows: 3, expected_rows: 7_u64)
    loaded = Transfer.run(source, InsertSink.new(db, "s7_native", ack: :sync))
    inserted(loaded, 7_u64)
    check(loaded.receipts.map(&.rows) == [3, 3, 1], "wrong batch grouping")
    http_client = HTTPClient.new(host: "127.0.0.1", port: http)
    inserted(Transfer.run(FileSource.new(native), InsertSink.new(http_client, "s7_http", ack: :sync)), 7_u64)
    inserted(Transfer.run(QuerySource.new(db, request), InsertSink.new(db, "s7_direct", ack: :sync)), 7_u64)

    # Fail in the last record, after two confirmed groups. No batch boundary
    # may be inferred from a successful read of this data by the source itself.
    bytes = File.read(rows).to_slice
    partial = FileSource.new(IO::Memory.new(bytes[0...-1]), :row_binary, schema: schema, batch_rows: 3)
    prefix = Transfer.run(partial, InsertSink.new(db, "s7_partial", ack: :sync))
    check(prefix.source_error.is_a?(Native::FormatError) && !prefix.sink_error, "truncated RowBinary accepted")
    check(prefix.accepted_rows == 6 && prefix.receipts.size == 2 && prefix.receipts.all?(&.receipt.status.confirmed?), "lost prefix")

    # A refusal after the first INSERT stops the SELECT. Its original outcome
    # must remain available even though the consumer exited nonlocally.
    limited_source = QuerySource.new(db, "SELECT number AS id FROM numbers(8) SETTINGS max_threads=1, max_block_size=2")
    refused = Transfer.run(limited_source, InsertSink.new(db, "s7_limited", ack: :sync))
    check(!refused.success? && refused.source_error.nil? && !refused.sink_error.nil?, "sink failure misclassified")
    check(refused.accepted_rows == 2 && refused.receipts.size == 2 && refused.receipts.last.receipt.status.unknown?, "invalid prefix")
    check(limited_source.outcome.not_nil!.stopped? && db.pool_stats.busy == 0, "query did not unwind")

    # Allow many complete blocks to stream before throwIf. The exact
    # delivered prefix varies with scheduling.
    late = QuerySource.new(db, "SELECT number AS n, throwIf(number >= 65536) AS boom FROM numbers(131072) " \
                               "SETTINGS max_block_size=1024, max_threads=1")
    path = File.join(root, "broken.native")
    failed = BatchFile.write(path, late)
    check(!failed.published? && !File.exists?(path) && failed.error.is_a?(QueryError), "published late error")
    outcome = late.outcome.not_nil!
    accepted = failed.transfer.not_nil!.accepted_rows
    check(outcome.failed? && outcome.error.as?(ServerError).try(&.code) == 395, "wrong late failure")
    check(0 < accepted <= 65_536 && accepted == outcome.delivered_rows, "lost SELECT prefix")
    check(db.scalar("SELECT toUInt8(42)", as: UInt8) == 42, "no recovery")

    empty_path = File.join(root, "empty.native")
    empty = QuerySource.new(db, "SELECT toUInt64(number) AS id FROM numbers(0)")
    file_result(BatchFile.write(empty_path, empty), 0_u64)
    headers = File.open(empty_path) { |file| Native::Reader.new(file).to_a }
    check(headers.size == 1 && headers.first.row_count == 0 && headers.first.schema == empty.schema, "lost empty header")
    check_embedded(db, root)
  end
  Client.open(host: "127.0.0.1", port: port) do |plain|
    wrong = QuerySource.new(plain, "SELECT toUInt8(4) AS id")
    Client.open(host: "127.0.0.1", port: port) do |destination|
      failed = Transfer.run(wrong, InsertSink.new(destination, "s7_limited", ack: :sync))
      check(failed.receipts.first.receipt.status.rejected? && failed.accepted_rows == 0, "Native sample mismatch accepted")
    end
  end
end

if ARGV.first == "fault"
  fault(ARGV[1].to_i)
else
  normal(ARGV[0].to_i, ARGV[1].to_i, ARGV[2], ARGV[3].to_i, ARGV[4])
end
