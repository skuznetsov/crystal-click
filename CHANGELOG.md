# CrystalClick releases

## Unreleased

- Find returned Native receive buffers by availability and share the
  existing idle capacity between 64 and 512 KiB lanes. The
  [Linux receive benchmark](docs/sdd/08-native-read-cost.md#receive-cache-stability)
  can also measure collection count and CPU per query.
- Protect the filled range shown to a Native receive callback even if
  it raises or returns without consuming the prefix. A later dedicated
  read and refill can no longer overwrite an escaped slice.
- Reduce work when decoding equal-width short strings from Native TCP
  and TLS. Sequential string and Map key scans now follow validated
  lengths within a receive buffer. Returned slices keep the same
  read-only lifetime. See the [Linux measurements and limitations](docs/sdd/08-native-read-cost.md#reading-short-strings-in-a-wide-block).

## 0.10.0

The first tagged release brings the ClickHouse client, binary formats and
MergeTree tools together in one Crystal shard. Start with the
[installation and first query](docs/sdk-guide.md#install-the-shard) or
[read a local data root](docs/library-guide.md#inspect-an-offline-catalog).

### Client

- Stream Native SELECT results over TCP or verified TLS. Use typed parameters,
  records, owned batches or read-only byte views.
- Track progress and cancel with a query handle. Inspect a running query by ID,
  compare EXPLAIN PLAN and PIPELINE, and read recorded execution statistics.
- Batch INSERTs and distinguish a confirmed write from a rejection or an
  unknown outcome. Reconcile ambiguous writes before retrying.
- Use bounded connection pools, pinned sessions, replica routing, HTTP/HTTPS,
  metrics, tracing or the optional crystal-db adapter.

### Formats and storage

- Read and write Native blocks and RowBinary streams on Crystal IO.
  Transfer batches between supported files, clients and storage adapters.
- Inspect offline Atomic catalogs, read selected columns from Wide and Compact
  parts, and create standalone parts for supported schemas.
- Maintain a separate Crystal-owned embedded MergeTree table with local inserts,
  scans, merges and recovery.

### Compatibility and operating limits

Use Crystal 1.21 or later. Storage requires libzstd. The SDK supports an
[explicit set of 22 type shapes](docs/sdd/00-crystal-click-sdk.md#s3-type-profile)
and uncompressed Native payloads. HTTP responses are buffered and bounded.
Storage has [separate format and codec profiles](docs/storage-reference.md).
Only open a quiescent copy of a ClickHouse data root. Keep new parts and
embedded tables outside a running server's directories.

The [qualification report](docs/sdd/07-platform-qualification.md) covers
specific macOS and Linux arm64 environments and local ClickHouse builds
26.9.22.1, 26.11.1.2919 and 27.1.1.2331-testing. The last is a development
build. Hosted ClickHouse Cloud and production clusters need separate validation.
