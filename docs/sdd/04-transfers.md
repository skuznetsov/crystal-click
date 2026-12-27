# Batch transfers and recovery

S7 joins the [SDK batch model](00-crystal-click-sdk.md#shared-data-contract)
to file, server and storage adapters. Start with the [runnable examples](../sdk-guide.md#batch-transfers).
See the [reference probes](02-reference-probes.md#s7-batch-transfers) for
the exact builds and negative controls.

## Choose a path

| Input or destination | Loader | What to use |
| --- | --- | --- |
| Custom in-process producer or consumer | `crystal-click/core` | Implement `BatchSource#produce` or `BatchSink#accept`. Run once with [Transfer](../../src/crystal-click/internal/transfer.cr). |
| Existing IO or path | `crystal-click/formats` | Read with `FileSource`, write caller-owned IO with `IOSink`, publish a new file with [BatchFile](../../src/crystal-click/internal/batch_file.cr). |
| Native query | `crystal-click/client` | Construct a lazy [QuerySource](../../src/crystal-click/internal/client_transfers.cr) from trusted SELECT text or a bound `QueryRequest`. |
| Server table | `crystal-click/client` | Use `InsertSink.new(client, "db.table", ack: :sync)` with a Native or HTTP client. |
| Quiescent parts or catalog | `crystal-click/storage` | Use [PartSource](../../src/crystal-click/internal/part_source.cr) or `OfflineSource`. The catalog retains authority over resolution and DDL. |
| Embedded MergeTree | `crystal-click/storage` | Use [EmbeddedSource](../../src/crystal-click/internal/embedded_batches.cr) and `EmbeddedSink`. The table retains authority over locks, inventory and publication. |

The loaders compose in either order. The storage loader includes the existing
storage library and its system dependencies. Neither storage nor formats opens
a socket. Keep the original `require "crystal-click"` for storage-only callers.
No generic arbitrary part writer, implicit type conversion, file format
detection, object store or distributed snapshot is introduced here.

## One pass and ownership

`Transfer.run(source, sink)` performs compatibility checks, consumes the
source synchronously, and returns a `TransferReport`. A known incompatible
schema or unserviceable client combination fails before consumption. The
first call to `source.each` claims the source under a mutex. A break, exception
or failed attempt consumes it. Subsequent and concurrent claims fail without
reopening the file or resending SQL. Supply a fresh source only for a
deliberately chosen new operation. Use each sink from a single producer.

1. Bind the first available schema. Compare every field by ordinal, name and
   nominal type. Repeated names remain addressable by index. A contradictory
   final header also fails. No renaming, sorting, casts or default filling.
2. Copy borrowed storage slices before calling application code. A retained
   batch survives later reads, disposal of the IO and release of storage locks.
   The report retains positions, counts, receipts and errors. The adapter
   never collects all input batches.
3. Treat a zero-row block as metadata. It creates no destination attempt.
   With no schema at EOF, strict mode fails. `strict: false` permits an
   untyped empty source only with an unconstrained sink. Passing an expected
   Native schema still requires an actual header.
4. Wait for one receipt before pulling another batch. Stop at the first
   unsuccessful receipt, thrown sink error or source failure. A thrown sink
   error is conservatively classified as `Unknown`. There is no automatic
   retry, background queue, rollback or cross-destination transaction.
5. The default report cap is 100,000 attempts. `max_receipts` must be positive.
   Detecting exhaustion can read one extra nonempty batch. That batch is
   never submitted. Size the cap and source batch size together.

`BatchPosition` records the first row of each attempt. All coordinates are
zero-based. `source_row_offset` counts rows in the actual scan. File
`byte_offset` is relative to the start of that consumption, including when
a caller-provided IO is already positioned. Storage adds `part_index`,
`part_name`, `part_path`, `mark_index`, `mark_row_offset` and `part_row_offset`.
Absent coordinates are unknown. Paths may become stale after a lock is
released and may contain sensitive information. Positions are evidence for
reconciliation. They confer no permission to resume a different snapshot.

## Formats and publication

[RowBinary](https://clickhouse.com/docs/reference/formats/RowBinary/RowBinary)
is a headerless sequence of fields. Its [reader and writer](../../src/crystal-click/internal/row_binary.cr)
use the exact [22-type SDK profile](00-crystal-click-sdk.md#s3-type-profile).
Construct `Schema.new(Array(Field))` or retain a batch's schema. A successful
decode cannot establish that a supplied schema was the producer's schema.
Persist schema, row count and application identity alongside headerless data.

Fixed-width numbers are little-endian. Strings preserve arbitrary bytes.
Array and map lengths use canonical VarUInt per row. Repeated map keys keep
their order. An absent nullable value consumes a flag only. Its in-memory
placeholder is initialized to zero or an empty string. A malformed length,
invalid flag, truncated row or exceeded budget retires the reader without
returning part of its unfinished batch. EOF exactly between records is
indistinguishable from a shorter valid input. `expected_rows` detects a short
stream at EOF and refuses a whole batch that would exceed the count.

`batch_rows` defaults to 8,192 for RowBinary and is capped by
`Native::Limits#max_rows`. Default limits per batch are 1,024 fields, 1,048,576
rows, 65,536 bytes per name, 16,777,216 combined array/map entries and 64 MiB
each for wire bytes and expanded lanes. Expanded accounting includes
offsets, null maps, string references and payloads. Container capacity,
temporary encoding buffers, object overhead and caller-retained batches
consume additional memory. Reduce the batch size for large values.
[Standalone Native](https://clickhouse.com/docs/interfaces/formats/Native)
preserves input block boundaries and headers. Its existing limits apply per
block. Neither adapter adds a compression envelope or a file checksum.

`IOSink` preflights each batch. An IO exception after the first attempted
write retires the sink, even if the exception has the same type as a codec
error. The caller flushes and closes borrowed IO and handles those errors.
A path source opens lazily and closes its own file on all exits.

`BatchFile.write` stages beside the target in a trusted local directory,
flushes and closes after successful enumeration, then installs a new name
using an exclusive [hard link](https://crystal-lang.org/api/1.22.0/File.html).
An existing target, dangling symlink or competing creator wins. A failed
transfer leaves the final name unpublished. A known empty schema produces
one zero-row Native header or a zero-byte RowBinary file. A platform without
hard links fails publication. There is no copy fallback or power-loss
durability claim. A crash or cleanup failure can leave a private staging link.
Check `published?`, `error` and `cleanup_error` independently. A setup failure
can leave `transfer` nil.

## Network transfers

A Native source retains `outcome` after terminal success, query failure or
an early exit. Inspect the [query evidence](01-query-observability.md) separately
from write receipts. Slow consumers hold a lease and use the query deadline.
A shared one-slot client cannot do a simultaneous SELECT and INSERT and is
refused before dispatch. With multiple concurrent streams, use separate
bounded clients or reserve sufficient leases for the writes.

One nonempty batch creates one synchronous INSERT. The Native sample check
and the [S5 acknowledgement rules](00-crystal-click-sdk.md#writes-and-acknowledgement)
remain in effect. For HTTP the [validated response boundary](03-deployment.md)
applies. Unwrap `InsertBatchReceipt#insert` for the original acknowledgement,
query ID and available attempt identity. There is no streaming HTTP SELECT
adapter or server-side async mode in this slice.

## Storage sources

The adapters admit only the intersection of the physical reader, selected
DDL and SDK field types. The ordered selections exercised here are as follows.

| Source | Qualified declarations and constraints |
| --- | --- |
| Wide | `UInt64`, `String`, `Nullable(UInt64)`, `Nullable(String)`, `Array(UInt64)`, `Array(String)` on the selected layouts. Array sizes are converted to cumulative offsets for each new batch. |
| Compact | `UInt64`, `String`, `Nullable(UInt64)` on the qualified layout. The existing typed reader refuses the probed `Array(String)` selection before a callback. |
| Offline | Same reader restrictions plus exact DDL and covering-part resolution. Select unique physical fields. ALIAS columns, missing or conflicting declarations and unsupported engines fail. |
| Embedded | A `UInt64` key followed by `String`, or the declared JSON scalar paths, exposed as `value_name.path` in manifest order. Paths admit String, signed and unsigned 8/16/32/64-bit integers, Float32 and Float64. |

Use immutable local copies with valid part names. A part scan follows the
selected part order and preserves physical marks even if a batch splits one.
A catalog scan requires `quiescent: true`. The caller must keep metadata,
the part inventory and files fixed from construction through completion.
The flag provides no synchronization with a live ClickHouse process. The
resolver cannot attest to server Active state. Typical construction looks
like this for an existing snapshot.

```crystal
require "crystal-click/storage"
require "crystal-click/formats"

catalog = CrystalClick::OfflineCatalog.open("/snapshots/clickhouse")
table = catalog.table("default", "events")
source = CrystalClick::OfflineSource.new(table, ["id", "label"], 4096, quiescent: true)
export = CrystalClick::BatchFile.write("/exports/events.native", source)
raise "incomplete export" unless export.published?
```

For selected paths use
`TypedPartTable.open_selected_typed(paths, ["id", "label"])` followed by
`PartSource.new(reader, batch_rows: 4096)`. `checksum_verification` preserves
the reader's own level. `SizeChecked` only establishes selected sizes.
Compressed framing checks can detect a bad method byte while a same-size
change to a skipped frame checksum can pass. Verify a snapshot independently
where content integrity is required.

The embedded adapter keeps the table's shared reader lock across each scan,
including sink callbacks. It checks declared physical hashes for each part
before yielding its first batch. The table must remain in a trusted local
directory. Never reenter a write on the same table from a callback. Adapter
writes to the active table are refused across handles in this process.
The [exclusive publisher](07-platform-qualification.md) on macOS and supported
Linux filesystems publishes one nonempty batch as one part. Supply
nondecreasing keys within each batch. This gives no global sort across parts.
Do not infer server attachment or replication from local publication.

## Recovery

Check `report.success?` first. Inspect both `source_error` and `sink_error`
and the ordered `receipts` on failure. A source error may follow successful
attempts without adding a failing destination receipt. A mismatch known
before enumeration can leave the receipt list empty. An attempt's `rows`
is the submitted count. `accepted_rows` includes only the first three
statuses below. Never persist raw exceptions, SQL, paths or credentials in
shared telemetry.

| Status | Evidence | Recovery |
| --- | --- | --- |
| `Accepted` | A local writer returned for the batch. | Finish caller-owned IO or check the separate file publication result. Staged bytes may already be gone. |
| `Published` | The embedded writer returned a committed part name. | Retain the name and validate the inventory before considering another operation. |
| `Confirmed` | The server acknowledged the synchronous group. | Keep its identity and exclude that prefix from retries. |
| `NotSent` | Dispatch was impossible. | Correct local validation or resource availability. Check earlier attempts separately. |
| `Rejected` | Validation or a pre-upload refusal prevented this attempt. | Resolve the schema, ordering or destination issue before a new operation. |
| `Unknown` | A prefix or the whole attempt may already be visible. | Reconcile using application keys, the destination and retained evidence. Never replay based only on a missing response or a query ID. |

Requalify after changing a codec, type mapping, physical layout, server,
compiler, filesystem or publication protocol. A broader type in one reader
does not automatically widen the other adapters.
