# Compact JSON/Object reader frontier

Document status: W263 six-layout/multi-chunk native baseline RED qualified; coordinate prerequisite
VERIFIED within its focused scope; advanced inline preparation prerequisite
VERIFIED; bounded internal V1 MRK3/MAP, V2 MRK4/MAP and V3 MRK4/ADVANCED_CHUNKED
roots, bounded MRK3 COMPACT Dynamic frames, propagated ordinary String-v1,
and MRK3/MRK4 MAP_WITH_BUCKETS/ADVANCED/ADVANCED_CHUNKED in all 48 captured
root cells VERIFIED; bounded recursive/public/offline readers VERIFIED within
the unchanged 48-part capture and four captured declaration shapes
(2026-10-12).
Baseline: `efb84e8d96a378e4833b8ca63a9f5fa16743d78e` (W262).
Qualified transition: bind persisted JSON/Object sites to the existing recursive Compact lifecycle,
Object codecs and public selected-column consumers. The full
types, MV/projection and subsequent memory/performance objective remains ACTIVE.
This transition does not redefine completion or establish <=10% speed parity.

The latest qualification below governs current admission. Older checkpoint
sections are revision-scoped history; their former refusals and next steps do
not override a later qualification.

## Copy-based reads of filtered Compact JSON

For an admitted root Advanced JSON scan with MRK4 substream marks, use the
SharedData structure and `Copy` streams to assemble the full JSON value.
Select the required physical spans before decompression. A compressed frame
that also carries required bytes still participates in checksum validation.
The part's mark and callback metadata must describe the selected grid even
when the reader leaves a stream unopened.
ClickHouse uses the same representation for full Advanced JSON values when
its Compact reader can seek to individual substreams. See the
[ClickHouse SharedData reader](https://github.com/ClickHouse/ClickHouse/blob/f18618f778f11bee55b37e189a40e2f62cf29d7e/src/DataTypes/Serializations/SerializationObjectSharedData.cpp#L1585-L1651).

Default to this read policy for `scan_compact_json_filtered` and
`scan_compact_json_filtered_rows`. Both entry points accept
`verify_copy_data: true` to read the per-path `Data` and verify agreement on
every row in the selected marks. Keep existing verification where an
independent substream seek or the admitted Copy decoder is unavailable.
Loading a path directly follows that path's serialization. The full-column
read grants no validation receipt for bytes in skipped frames.

Validate layout, chunk counts, path indexes, payload encodings, and limits
for the Copy stream. Validate rejected rows inside a selected mark without
populating output cells for them. Authenticate the predicate and consumed
JSON frames at read time and again before ordered delivery. Never retry
malformed input through a different read policy.

Test a corrupt Data-only frame and a corrupt consumed frame on the same
part. The Copy read returns the original output in the first case and fails
before delivery in the second. Strict verification rejects both and a
checksummed Copy/Data mismatch. Cover zero and sparse selections, full and
packed batches, source mutation, and one and four workers. Compare exact
RowBinary and source offsets with ClickHouse. Count actual frame inflation
for the pinned overflow part and run the grouped Release specs. The change
can be reverted as one commit.

## Filter-first Advanced root JSON scan

The first filter-first implementation below describes the strict validation
policy now exposed by `verify_copy_data: true`.

The first filter-first slice targets one regular Compact part with plain MRK4
marks, one root Advanced JSON column, and one ordinary UInt64 companion. The
caller supplies a UInt64 predicate. The scan evaluates it in physical row
order and retains mark-local indexes. It prepares JSON only for marks with a
nonempty selection, then delivers borrowed columnar marks and their matching
indexes in physical order. Parallel workers may prepare batches ahead of the
callback. Each worker owns its decode budget and output arena.

The source binding covers the part metadata, every frame used to decide the
predicate, and every frame used for the chosen JSON mark streams. Verify those
frames at read and before ordered delivery. Run the exact SharedData Copy/Data
comparison for each decoded mark. A compressed frame shared by two columns can
be inflated for the predicate. A bad frame exclusive to a skipped JSON mark
can escape this selected-frame check. The whole-grid scan verifies its complete
JSON source. Other profiles and layouts are outside this slice.

Required controls are a zero-selection scan, first surviving mark other than
zero, noncontiguous selected marks, full selection, checksum failure in a
touched frame, a valid-checksum Copy/Data disagreement, and a key frame change
between callbacks. Cross-check the selected rows against the eager scan and an
ordered ClickHouse RowBinary export. Compare p50 and p95 and count actual LZ4
calls with one and four workers on the pinned overflow part. Include predicate
reads, selected preparation, and source validation in the read interval.

The grouped Release run passed 92 examples with the native plain and overflow
fixtures enabled. A synthetic part also exercised a noncontiguous selection,
changed checksum bytes in key and JSON frames between callbacks with an
unchanged `checksums.txt`, and a selected Copy/Data mismatch with valid
checksums. See the
[filter-first scan measurements and commands](COMPACT_JSON_SCAN_BENCHMARK.md#filter-first-advanced-root-json-scan).

## Row selection inside Advanced root JSON marks

`scan_compact_json_filtered_rows` uses the same selected mark plan and delivers
a packed batch with one row for each matching physical offset. All columns use
the packed order. The callback borrows the sorted offsets and the worker's
output arena. The batch location describes the physical start of the mark.
Adding a matching offset to that location identifies the corresponding source
row, including when the mark has gaps. The full-mark API remains available.

Retain the filter-first source receipt, ordered delivery and callback-time
recheck. Traversal must validate counts and value encodings for rejected rows
in a selected mark. Strict mode also requires SharedData Copy and Data to
agree on every row. The row mask operates after block inflation. A selected
mark needs the same authenticated frames for full Copy/Data verification
whether its output is packed or complete.

For a partial selection, each output arena reuses a source-to-packed row map.
The strict decoder also retains a slab of Copy payload coordinates. It groups
references by physical path so the decoder can reconcile them with the path's
Data stream before appending matches. The output workspace limit covers
retained capacity and growth.

Verify packed offsets, column alignment, repeat use, zero and full selection,
and parallel delivery in the columnar specs. Change Copy on a rejected row in
a selected mark while preserving its checksums. The scan must refuse before
publishing that mark. Run the existing source mutation and decoder guards, and
compare both APIs byte for byte with ordered ClickHouse RowBinary. Compare
paired read p50/p95 and actual LZ4 calls on the pinned overflow part with one
and four workers. A spread mask that keeps one row in four while visiting all
marks isolates work inside the decoder from mark pruning. The isolated reader
change can be reverted as one commit if validation or compatibility regresses.

### Sparse mark buffer ownership

For validated sparse root JSON scans, the selected capture owns fresh range
buffers. The framer and bulk cursor may borrow their checked extents while the
capture is alive. Public snapshots and callback-visible values must remain
independent of source storage. Keep the complete selected-mark preflight,
source revalidation before callbacks, and the existing shared codec budgets.
The predicate and JSON captures may share one exclusive decode workspace.
Charge its retained capacity while it spans both captures. A complete frame
with one destination can decode directly into its fresh range buffer.
Overlapping ranges still get independently writable results.
Copy/Data comparison scratch may retain capacity between paths and marks
if it clears borrowed references between paths and charges retained workspace
to the existing limit.

Run the physical capture and columnar Release specs with the pinned overflow
fixture. Check public snapshot isolation, source mutation, workspace limits,
and an exception followed by a retry on the same arena. The malformed Copy
entry in a rejected row must still refuse the batch. Compare clean builds
before and after on the same marks with one and four workers, Boehm enabled,
and exact RowBinary and physical offsets. Revert the optimization as one
commit if those invariants regress.

## Recursive/public/offline checkpoint — qualified within scope

Qualification over `39b16a039e78806be3df4a9f31e0b198055b0160`:
the exact 63-path affected-consumer cohort passes 426 examples in each final
serial DEBUG and actual RELEASE run (root tools `077f56`, `4c0469`), zero
failures/errors/pending. The focused frozen-native/adversary run passes 65
examples (`4c5695`); the narrow Dynamic DDL regression cohort passes ten
(`814a42`). The complete retained root diagnostic (`d11234`, exit 0) checks
all 48 physical layouts/native rows and passes 48 readers / 192 operations.
Final production/source-test-script seals match their pre-run seals; original
capture pins, frozen positive pair and all three protected specs are unchanged.
See [the curated evidence](../.landmark/evidence/compact-recursive-json-public-w263.json)
for exact commands, input prerequisites, hashes, causal RED and residuals.

The four qualified declarations are root JSON, `Array(JSON)`,
`Array(Tuple(doc JSON, slot UInt8))` and `Tuple(left JSON, right JSON)` with
the capture's exact JSON schema. Public selected reads preserve caller column
order and existing ObjectDocument, ObjectDocument-array and StorageColumnValue
carriers. Compact-only offline `.values` uses cumulative checked row/String/
Tuple limits. Physical integration retains independent site prefixes, grids
and original whole-data coordinates, completes the selected parent lifecycle
before publication, and reuses existing logical Object codecs. This is not
admission of arbitrary JSON-containing recursive schemas or inner Object roles.

Seventeen owned adversaries cover parent association/count mismatch, empty/EOF
preflight, callback/sibling/column provenance, authenticated shard bytes and
marks, same-operation budget ownership, cumulative offline limits and later
candidate corruption before callbacks. Equal-total Array redistribution is
valid changed data. Re-encoding an Advanced tape while remapping only outer
marks invalidated inner saved pairs; two in-place LZ4 approaches were rejected
by incomplete/aliased-byte fixture checks. Their apparent refusals were not
valid count-mismatch evidence. The final MAP MRK3 disposable-copy mutation
changes only two logical size words, remaps all outer marks, authenticates the
entire reopened tape and independently checks changed row association.

An old W257 whitespace-Dynamic refusal was independently RED on unchanged HEAD.
W262 already admits that lexical form. The narrow DDL/part comparison now uses
the resolved Dynamic descriptor only when it matches the selected type; source
identity and JSON comparisons are unchanged. An exact whitespace-positive
transform and detached Wide-part readback pass; actual unsupported caps,
aliases, ambiguity and DDL mismatches still refuse before callbacks. This is
not a new native ClickHouse writer cross-read.

The first RELEASE attempt stopped with exit 143 before any test output. It is
not a failed assertion or test GREEN. A watchdog is visible in the runner, but
the signal issuer is not retained. Only the timeout changed from 180 to 360
seconds for the successful retry; the 12 GiB/50%-free guards, one compiler,
code, oracles, exact cohort and actual `--release` mode stayed unchanged.

Root adversary verdict: ROBUST within the stated finite scope, not general
Compact compatibility. Two source-observed limitations remain explicit:

- Public preflight and reads can repeat whole-grid preparation under a shared
  consumptive transport budget. A scan can exhaust cumulative work limits even
  when one preparation fits. No single-preparation/granule-only-I/O, large-part
  scale or RSS claim is made; optimization remains deferred per user priority.
- A supported outer topology is not proof of every Object inner role. The
  finite MRK3 framer supports the captured scalar grammar; other typed roles
  can still fail Unsupported. All-zero child marks and arbitrary owners,
  buckets, mixed versions/profiles and untested chunks remain unqualified.

The separate [W265 writer frontier](COMPACT_PART_WRITER_FRONTIER.md) extends
the bounded static/plain-MRK3 coordinator to plain MRK4, reusing logical
traversal, codecs, role plans and neutral publication machinery, not compressed
Wide `.bin`/`.mrk2` lane envelopes. Its finite stock-reference/native cross-read
does not write JSON or qualify every locally admitted static declaration.
The exact affected-reader DEBUG and partitioned actual-RELEASE checks pass.
Next writer boundaries are stateful/context-owned Dynamic/JSON:
per-granule prefix/body/suffix state, propagated profiles and source-owned
statistics require their own native falsifiers rather than relabeling the
stateless tape-slicing shortcut. The reader qualification above is unchanged.

## Recursive/public continuation seal — historical admission RED

The following pre-edit contract and RED record describe this transition before
the qualification above. Future-tense instructions are historical, not a new
request to rerun or replace frozen oracles.

Anchor: `39b16a039e78806be3df4a9f31e0b198055b0160`. The captured root
qualification is unchanged. The next capability is the existing public carriers
for `root`, `docs Array(JSON)`, `tagged Array(Tuple(doc JSON, slot UInt8))`
and `pair Tuple(left JSON, right JSON)` over the original 48-part matrix.
Each JSON site keeps an independent prefix, occurrence grid, frozen roster and
whole-`data.bin` coordinate owner. Parent Array sizes associate decoded child
values with rows; equal nominal JSON declarations do not permit sibling reuse.
This is recursive physical integration, not a second logical value codec.

The existing protected public native spec requires a `green` capture manifest;
the available immutable capture is `baseline`. Running that combination would
fail in fixture authentication, not demonstrate reader RED. Do not relabel the
manifest, change the protected spec or weaken its gate. New owned files
`spec/compact_json_recursive_public_native_w263_spec.cr` and
`spec/support/compact_json_recursive_public_w263_fixture.cr` will authenticate
the baseline as baseline, pin its complete roster/inventories and compare the
native rows with the existing independent literals before testing successful
public reads. Missing evidence must fail, not silently omit examples.

First probe: the unchanged production must pass each cell's UInt64 control and
native authentication, then fail the positive recursive/public reads at its
actual Compact declaration guard. Root executes this probe serially before any
production edit; compile/helper failures are not behavioral RED. Freeze the
positive oracle after valid RED. Exact production ownership and the shared
recursive reader contract are sealed after source inventory, before edits.

Risk: CAUTION (physical serialization and public admission). Rollback is an
atomic feature commit over the anchor; originals and three protected specs
remain untouched. The strongest failure is plausible child values bound to the
wrong parent row, tuple sibling, callback interval or selected mark. Guard
checks must include empty/unequal arrays, independent sibling literals, full/
single/cross/EOF reads, later corruption before callbacks, saved-pair/site
provenance and the same operation's checked budgets. Root JSON must retain the
ObjectDocument carrier, direct Array(JSON) the ObjectDocument-array carrier,
and recursive containers StorageColumnValue. Empty candidate and EOF paths
must prepare the complete selected physical grid; offline `.values` needs its
own Compact-aware opening rather than an accidental Wide-only fallback.

DoD: the exact previous 47-path/308-example cohort plus the new immutable native
matrix and owned recursive/public adversaries, in serial DEBUG and RELEASE;
all 48 root diagnostic cells must remain green. Additional affected consumer
regressions are enumerated with the production seal. There must be no skipped/
pending cells, native-data regeneration or changed literal expectations. This
does not admit JSON in arbitrary Dynamic/Variant arms, mixed profiles,
compressed marks, Compact writing, projection backends or performance parity.
Those remain obligations of the full ACTIVE goal, not exclusions from it.

### Measured admission RED and production ownership

Root tool `5ae43c` executes the owned positive matrix on unchanged production
(`src` SHA-256 `1934c50f23218491cf4649162cd4529a508ca944cb65a693ca9a2fd336d3855f`):
48 examples, zero assertion failures, 48 errors, zero pending, exit 1.
The retained first/last failure samples all reach the existing Compact
declaration guard at `compact_part_table.cr:69`, after native authentication
and the two PK controls. The long output is truncated; it is not a retained
full per-cell exception ledger. This establishes real public admission RED,
not a completed recursive physical test or the later offline assertions.
The positive spec is frozen at
`0e1ad349c246f81272e4e19f7c9172fe0e2b3afe341382214d874ad5c0e60ef8`;
its support helper at
`390d580927432f26e6811a11cfa2cff8899461cddc4e0830170ef5b4d353fc83`.
Original metadata and protected specs retain their previous hashes.

The engine contract is `CompactRecursiveJsonColumnReader.open(part, column,
expected_schema, limits:, transport_limits:, codec_budget:, transport_budget:)`,
`read_marks(first_mark, count, observer?) -> Array(Array(StorageColumnValue))`,
`validate_complete_schedule(observer?)`, and the existing Compact reader
metadata/workspace accessors. `storage_value_shape_for_mark(mark_index)` returns
only metadata derived from authenticated occurrence grids, without decoding;
its element count includes both Array children and Tuple slots. It is used to
preflight compatibility carriers, not to replace parent/child row counts.
Root JSON delegates to the qualified root reader.
Recursive Array/Tuple sites use one authenticated whole-column granule cursor,
independent site prefix/schedule/grid owners, and a parent lifecycle ledger.
The only ordinary recursive leaf newly needed by this capture is UInt8; other
BinaryBulk leaves need a separate source-backed consumer seam and qualification,
not fictitious complete child windows. This slice qualifies the four captured
declaration shapes, not all possible recursive schemas or leaf combinations.

The parent ledger finishes exact prefix/body/suffix traversal and the whole
cursor before site preparation can validate or publish. MRK3 child extents keep
original shard/column/mark provenance; MRK4 keeps exact named source order.
No fabricated child shards, rebased persisted pairs or weakened root-only MRK3
guard are permitted. Site coordinates may be noncontiguous, but each callback
maps to its original whole-data interval. Preparation and decode retain the
same operation budget. Physical parent rows, inherited logical occurrences and
Array child occurrences remain separate typed counts. Array-level and type
descriptor-depth inheritance are independent; SharedData version is neither.

Engine ownership: new `compact_recursive_json_*.cr` and
`compact_recursive_object_shared_inline_coordinate_context.cr`; narrow shared
source protocol changes in `compact_json_object_map_tape_framer.cr` and
`compact_static_json_advanced_prepared_mark.cr`, plus the new Compact context's
retained capture census in `object_shared_advanced_inline_prepared.cr`.
The Advanced prepared-mark owner now retains its child occurrence grid for
decode; its logical census must include that grid and both detached count
arrays. This is a named retained-owner check, not allocator capacity or RSS.
The narrow selected-profile predicate in `compact_serialization_profile.cr`
must recognize implicit JSON paths under the admitted Array/Tuple containers:
their nominal descriptors do not enumerate the paths' String children. Keep
the existing propagated-versions rule and metadata validation; the native S1
recursive cells and old profile regressions are its guard. This is a
source-anchored consumer fix, not a separate logical codec or a fabricated
root-column profile.
`compact_static_json_bulk_column_reader.cr` gains only a checked
`read_marks_with_budget(first_mark, count, budget, observer)` entry to its
existing read core. It rejects write-direction, mismatched limits and a budget
foreign to any explicitly supplied owner. Existing overloads keep implicit
per-call freshness and explicit cumulative semantics. Root delegation and
StorageColumnValue wrapper assembly must share this single operation budget;
the original root matrix and same/foreign-budget controls guard the seam.
Root source review found that slot/name/interval equality is not byte provenance,
and authentication against some saved grid interval is not selected-parent
ownership. The additional narrow engine seam in `compact_part_physical_context.cr`
is `validate_parent_granule!`: exact selected column roster, mark-specific saved
intervals, physical row count/offset and authenticated payload bytes. Recursive
site extents must resolve to authenticated parent shard owners, not retain an
untrusted metadata-equivalent shard. Guard tests cover altered bytes, wrong
column, relabeled mark and wrong physical row metadata. This is source-review
evidence until those tests are executed; it is not a behavioral RED claim.
Existing root framing/coordinate checks and Wide reader stay unchanged.
Facade ownership: `compact_json_column_adapter.cr`,
`compact_json_mark_preflight.cr`, `compact_part_table.cr`,
`offline_column_value.cr`, `offline_table.cr`, and
`offline_table/compact_json_values_materializer.cr`. Preserve the BinaryValue/
Dynamic path and Wide Object materializer. Mixed Wide/Compact JSON `.values`
candidates must fail closed before allocation in this unqualified slice.
Admission is limited to the four captured structural topologies; arbitrary
Tuple branches with Array children do not share this phase schedule and must
fail closed. The new metadata-only admission falsifier checks this boundary.
Root owns `src/crystal_click.cr`, docs, serial tests and final integration.
Any other production path requires a revised ownership seal before editing.

Owned adversaries: `spec/compact_json_recursive_public_w263_adversary_spec.cr`
and `spec/support/compact_json_recursive_public_w263_mutant_fixture.cr`.
Do not edit the frozen positive pair or protected originals. Equal-total Array
size redistribution is valid changed data, not structural corruption; use
immutable row oracles or explicitly check changed association. Additional DoD
includes a cumulative offline Tuple-cell discriminator calibrated from the
authenticated per-mark recursive carriers: every fresh per-mark control must
fit the selected cap while the full result refuses it. The separate 15-cell
lower-bound refusal alone cannot establish that budgets do not reset per mark.
Additional DoD
paths are `recursive_array_table_w187_spec.cr`,
`recursive_storage_compact_w188_spec.cr`,
`recursive_storage_reader_budget_w186_spec.cr`,
`recursive_storage_values_budget_w186_spec.cr`,
`recursive_storage_table_w186_spec.cr`, `object_offline_table_w130_spec.cr`,
`pk_candidates_spec.cr` and `offline_materialized_view_transform_w257_spec.cr`,
all under `spec/`. The changed offline result union also requires
`offline_dynamic_ddl_w262_spec.cr`, `offline_catalog_w95_tuple_values_spec.cr`,
`aggregate_count_offline_w177_spec.cr`, `offline_catalog_w82_spec.cr`,
`offline_catalog_w83_spec.cr` and `offline_catalog_w85_spec.cr`. Together this
is the exact 63-path cohort, including the prior 47-path static/Dynamic Compact
facade regressions. No compiler/native work runs in parallel.

## MRK3 shared-data checkpoint — qualified within scope

Qualification over `d8d150479d030b52f71c86279a9b55f8f00907b1`: the exact
47-path cohort passes 308 examples in each final serial DEBUG and RELEASE run
(root tools `29ef15`, `3ca128`), zero failures/errors/pending. The final original
capture diagnostic (`69bf80`, exit 0) authenticates all 48 physical layouts and
native literal rows and passes all 48 readers / 192 EOF-first, single-mark,
cross-mark and full operations. Production and source/test/script seals are
unchanged across the final runs and diagnostic. This is the captured finite
internal-root matrix, not all JSON layouts or public/recursive admission.

The twelve new cells are plain MRK3 Object wire v4 / Dynamic v3, SharedData
v1 MAP_WITH_BUCKETS, v2 ADVANCED and v3 ADVANCED_CHUNKED, two buckets,
String-v0/v1 and Variant-BASIC/COMPACT. The unchanged native positive oracle
pins rows, Float64 bits, complete-first/empty-later statistics and exact mark
operations. Original stock fixtures have an empty bucket and a nonempty bucket;
they do not establish two nonempty buckets or arbitrary chunk/profile coverage.

MRK3 now retains authenticated positional callback extents. Bucket MAP counts
and role completion are bucket-local. A separate Advanced tape grammar owner
frames seven contiguous lanes per bucket and the Copy trio; nested Dynamic arm
envelopes use their retained String profile. Existing value codecs and prepared
decoders remain the semantic boundary. Advanced saved pairs corroborate framed
extents; they are not unproved delimiters. All positional descriptors use the
same operation budget and are preflighted before cursor/roster mutation.

Fifteen new adversaries include three per-layout late version, sealed-bucket
and deferred inner-tag checks, plus exact selected-slot/budget, wrong-column,
wrong/in-grid and out-of-grid mark, unauthenticated nonpublication and failed
preflight controls. Source review and measured RED separate physical ownership
from a merely canonical `:mark=N` label. A metadata-only MRK3 guard now checks
the retained shard against its raw column and exact selected saved mark slot,
before callback comparison; it adds no payload read or detached grid snapshot.
Generic coordinate and MRK4 named-role behavior remain unchanged.

The one-bucket mutation is transport-valid but outside the sealed schedule;
its early refusal is not a body-contradiction test. Inner BinaryValue semantics
remain deferred to selected decoding. The authenticated/raw wire-budget delta
equals retained body byte sizes because authenticated slice construction checks
those bytes; a zero-delta assumption was refuted, not turned into a production
change. Instrumentation compile errors and a zero-example filter are not RED.

Root adversary ROBUST within this finite scope, based on actual source checks,
measured guard RED/GREEN, unchanged native literals and both regression modes.
Luna reviews remain correlated. The original 504-file capture, sibling manifests
and three user-owned specs are unchanged. Formatting covers owned candidate
files; the two frozen positive oracle files retain their original hashes.
See [MRK3 shared-layout evidence](../.landmark/evidence/compact-static-json-mrk3-shared-layouts-w263.json).
Refresh after source/test/profile/capture/compiler/consumer drift or widening.

Next: recursive/public/offline JSON admission, then a separate Compact writer
backend. Static MRK3 writing should precede MRK4 and context-owned Dynamic/JSON
extension. Recursive logical codecs are reusable, Wide physical lane envelopes
are not. Mixed-version marks, arbitrary buckets, compressed marks, full types,
MV/projection composition and performance remain open. Full goal ACTIVE;
local atomic commit only, no push or <=10% speed-parity claim.

### Transition anchor and measured RED

Anchor: `d8d150479d030b52f71c86279a9b55f8f00907b1`. The current native
diagnostic has 36 passing root cells and twelve explicit MRK3 non-MAP
refusals. The selected transition must add capability, not merely remove a
guard or relabel Unsupported as corruption: read the stock MRK3 root cells
for Object wire v4 / Dynamic v3, SharedData v1 MAP_WITH_BUCKETS, v2 ADVANCED
and v3 ADVANCED_CHUNKED, two buckets, S0/S1 and BASIC/COMPACT.

The existing recursive value codecs and authenticated physical-plan owners
remain the serde boundary. MRK3 provides an unlabelled granule byte tape,
unlike MRK4's persisted callback roster. Its framer must derive the exact
bucket-specific prefix/body/suffix spans and callback order from source
grammar, without inventing MRK4 names or using column-local offsets as
whole-data saved-pair coordinates. No values may escape before preparation
of the complete selected-root mark grid. Inner value semantics stay deferred
where the existing lazy-reader contract permits them.

Risk is CAUTION; rollback is the atomic feature commit over the anchor above.
The strongest likely failure is assigning repeated bucket MAP roles or
Advanced/Copy coordinates to the wrong bytes while still producing plausible
rows. Matching falsifiers must include authenticated original native rows and
Float64 bits, EOF-first/single/cross/full reads, late structural corruption
with valid transport, selected inner corruption, budget/owner boundaries and
preserved existing profiles. A new native positive spec must first fail at
the present explicit guard. Root owns guarded serial execution; Luna owns
disjoint implementation/test work only after source inventory and measured RED.

DoD: the exact previously qualified 45-path cohort plus the new positive and
adversary specs must pass in DEBUG and RELEASE. The original 48-cell diagnostic
must authenticate all physical layouts and native rows and read all 48 root
cells, with no pending/skipped cases or weakened old controls. If investigation
reveals a different indispensable boundary, update this transition before
widening implementation rather than hiding it behind a fixture exception.

Recursive/public/offline JSON, arbitrary buckets, mixed-version marks,
compressed marks, physical Compact writing, remaining types/MV/projections
and performance remain separate unclosed obligations of the full active goal.
No public admission or speed claim follows from this root matrix alone.

### Measured RED and implementation ownership

Root tool `9f50c2` executes the new twelve-cell positive spec against unchanged
production (`src` seal `efdc1f0d972ef759f4c940a5489d5d2d91fad1c9860be3df0a70d1c51e611e27`):
12 examples, zero assertion failures, twelve explicit existing Unsupported
errors, zero pending. The positive spec is frozen at SHA-256
`7694af027d0f555266e61e1eb08abfef3bc6cedb20eef860ad0766c2f78ef79f`;
its authenticated fixture is frozen at
`c4024df76e30da6a9281522aa9e4566c137d0c9948289e4d59159a969d3aec81`.
Earlier attempts exposed helper-only null/hex APIs, an ambiguous layout-prefix
match and a full-part-vs-root Object-site mismatch; none is reader RED.

The source scatter hypothesis is refuted at the bucket-qualified parent-lane
boundary. Pinned `SerializationObjectSharedData.cpp:635-714,743-885` writes
seven contiguous lanes per bucket, then the Copy trio. CHUNKED groups all
chunks within each lane. Nested Dynamic callbacks all return the parent Data
buffer (`:396-420`); they do not interrupt that parent extent. Source evidence
establishes ordering, not provenance of the separately pinned runtime binary.
Use a sequential grammar owner, not a synthetic named roster or scatter layer.

Implementation ownership is disjoint:

- Engine Luna: `compact_static_json_bulk_column_reader.cr`,
  `compact_json_object_site_framer.cr`, `compact_json_object_map_tape_framer.cr`
  and, if needed, one separate MRK3 prepared-source validator class. Preserve
  MRK4's named-event validator; introduce an MRK3 ordered byte-extent law with
  authenticated owner/site, exact same budget and complete EOF coverage. MAP
  counts are bucket-local. All body slices use that authenticated context.
- Grammar Luna: new `compact_json_object_shared_advanced_tape_grammar.cr` only.
  Sequentially frame the seven bucket lanes and Copy from source grammar;
  nested Data Dynamic prefixes/discriminators/arm envelopes determine the Data
  end without constructing values. Saved pairs corroborate recovered intervals,
  never supply an unproven delimiter. Reuse existing materializers/decoders.
- Test Luna: new MRK3 shared-layout adversary spec and support fixture only.
  Root owns the positive test freeze, old matrix expectation transition, SDD,
  serial execution, final hostile review and exact-path local commit.

The first executable probe is the unchanged
`spec/compact_static_json_mrk3_shared_layouts_native_w263_spec.cr`, run with the
same pinned evidence roots, serial `run_safe.sh` guard and flags as the prior
45-path qualification. Its expected signal changes from twelve Unsupported
errors to twelve native literal/bit/profile successes. Final DoD adds that
spec and the new adversaries to the prior exact cohort in both DEBUG and
RELEASE, then runs `scripts/check_compact_static_json_root_matrix_w263.cr`
against the original capture: 48 layout/native checks and 48 reader successes.
Old native guard cases must become genuine positives, not pending/deleted
cases; unrelated negative controls and the three user-owned specs are preserved.

### First candidate: two distinct counterexamples

The first guarded candidate run (root tools `c720cc`, `e945a6`) executes the
unchanged twelve-cell positive spec: four successes, zero assertion failures,
eight errors, zero pending. Four MAP cells expose premature schedule binding
before the existing one-time materializer bind. The four propagated S1
Advanced cells refute the helper's fixed nested-S0 framing/callback census;
the corresponding four S0 Advanced cells pass.

This is not evidence of a source/runtime mismatch. In the pinned source,
`DataTypeObject.cpp:185-187` and `DataTypeDynamic.cpp:62-67` propagate
`SerializationInfoSettings` into the already-created Dynamic serializer;
`SerializationDynamic.cpp:1310-1313` uses those retained settings to create
child serializers. The fresh `SerializeBinaryBulkSettings` at
`SerializationObjectSharedData.cpp:376-388` controls the bulk operation, not
that retained String profile. `SerializationString.cpp:865-895,938-1003`
writes S1's per-row UInt64 raw byte sizes, followed by the raw character lane,
and emits the additional size callback even for an empty arm. The pinned
`ColumnString.h:40,141-142,185-193` stores strings without NUL terminators;
zero lengths are valid. The older terminator-inclusive interpretation was
refuted by this source, not admitted as a framing requirement.
The helper must use the explicitly admitted propagated profile; Copy's
separately constructed String serializer is a different boundary. Preserve
the frozen positive oracle and existing non-propagated profile refusal.

### Prepared-site provenance guard

Source review exposes a distinct metadata boundary: authenticating a shard
against some saved slot interval does not bind a canonical `:mark=N` label to
that exact mark or column. The ordinary reader supplies the correct label,
but a direct framer caller can relabel an independently valid shard. A
canonical spelling check alone is insufficient evidence of physical identity.

Before admitting the prepared MRK3 owner, add a metadata-only guard that binds
the root column and selected mark to the retained shard's exact saved slot
interval. No new payload read, exposed mutable roster or detached grid snapshot
is needed. Engine ownership may additionally cover
`compact_part_physical_context.cr`, `compact_columns_substreams.cr` and
`compact_object_shared_inline_coordinate_context.cr` for this narrow check.
Preserve generic coordinate contexts and existing MRK4 named-role behavior.
Test ownership remains the separate MRK3 shared-layout adversary spec/fixture.
First demonstrate that authenticated bytes can currently accept a different
canonical mark label; then require wrong-mark, wrong-column and out-of-grid
labels to fail before prepared publication, while the correctly bound source
still reads native literals. Include exact-budget and failed-preflight checks
for the new positional descriptor roster. These checks extend the same atomic
rollback and DEBUG/RELEASE DoD, not the admitted type/layout frontier.

The valid guard RED is the complete fifteen-case adversary run (root tools
`940ca9`, `b4b4d3`): fifteen examples, four failures, zero errors/pending.
Authenticated mark-zero bytes publish under both another in-grid mark and
an out-of-grid canonical label. A real `docs` slot mislabeled as root reaches
the later callback-roster rejection instead of the selected-slot guard.
Those three failures authorize the metadata-only fix. The fourth failure
is a separate wire-budget calibration assumption: authenticated slices
charge their byte validation while raw diagnostics do not; it must be
source-derived, not removed to make the test pass. Earlier fixture type
errors and a zero-example literal filter were instrumentation failures, not
behavioral RED evidence. Before the guard change, the corrected reader
passes the unchanged twelve native positives (`67ed0f`, `c9e53c`, twelve
examples, zero failures/errors/pending).

## MRK4 MAP_WITH_BUCKETS / ADVANCED checkpoint — qualified within scope

Qualification over `0e75688f40eea66d6731f2836e8068f68e28e5b5`: the exact
45-path cohort passes 273 examples in each final serial DEBUG and RELEASE run
(root tools `034b10`, `f33af2`), zero failures/errors/pending. Production and
source/test/script seals remain unchanged across both runs and the final
diagnostic. The authenticated original 48-cell diagnostic (tool `472a1e`,
exit 1) has 48 physical-layout/native-literal successes, 36 passing root cells
and exactly twelve explicit MRK3 non-MAP UnsupportedFormatError cells.
Its exit is the expected remaining-capability signal, not full-matrix GREEN.

The unchanged eight-cell native spec now qualifies plain MRK4 root Object
wire v4 with SharedData v1 MAP_WITH_BUCKETS or v2 ADVANCED, two buckets,
String-v0/v1 and Variant-BASIC/COMPACT. All rows and Float64 bits match the
independent stock/fixture literals for EOF-first, single-mark, cross-mark and
full reads. Existing recursive codecs and source-authenticated owners are
reused; production changes are only the bounded role gate and an early MRK3
non-MAP refusal. No new serde implementation or public dispatch is introduced.

Four native MRK3 bucketed cells exposed a schedule-only regression: the
single-MAP grammar walker reported duplicated sizes as corruption. The
unchanged native guard spec observes four failures (tool `15b31c`) before
containment; the final cohort and diagnostic restore all twelve explicit
Unsupported refusals without prepared publication. The hypothesis that
Tuple field names would cause an earlier Unsupported role error is refuted.

Fourteen new adversaries cover all eight syntactically valid callback-roster
reorders, plus per-layout late structural corruption, deferred inner shared
String-tag poison, and bucket-count 2-to-1 refusal. Mutation copies preserve
authenticated outer slot extents and compressed-frame geometry; Advanced
saved pairs are remapped before same-length poison. Six semantic/structural
cases passed initially; eight reorder errors were in the fixture's premature
prefix inspection, not reader behavior, and were corrected separately.
MRK4 MAP preparation does not validate shared-value String-v0 envelopes at
EOF. Advanced preparation checks its structural metadata; both defer inner
BinaryValue semantics until selected decoding. Do not infer eager semantic
validation or occurrence-cardinality proof from successful EOF preparation.

A final isolated copy differs from production only in the two admission
predicates (root source diff tools `ed2e18`, `cf738d`). Reverting them restores
exactly eight Unsupported errors with all 41 old controls passing (tool
`596740`); the final MRK3 containment guard remains present in that copy.
Root adversary ROBUST within this finite scope; Luna review is correlated,
not an independent replication. All original capture inventories, sibling
manifest hashes and protected specs are unchanged.

See [shared-layout evidence](../.landmark/evidence/compact-static-json-mrk4-shared-layouts-w263.json).
Refresh after source/test/profile/capture/compiler/consumer drift or widening.
Next: the twelve MRK3 non-MAP cells and recursive/public/offline admission.
Mixed-version marks, arbitrary buckets, compressed marks, Compact physical
writing, full types/MV/projection composition and performance remain open.
Goal ACTIVE; local atomic commit only, no push or speed-parity claim.

### Transition anchor and measured RED

Anchor: `0e75688f40eea66d6731f2836e8068f68e28e5b5`. The next transition moves
the eight existing native plain-MRK4 root cells for Object wire v4, SharedData
v1 MAP_WITH_BUCKETS or v2 ADVANCED, two buckets, String-v0/v1 and
Variant-BASIC/COMPACT. The unchanged native spec has eight errors, all the
explicit role-schedule UnsupportedFormatError (root tool `74e1ad`). The
first sandboxed attempt aborted before tests because `ps` was unavailable;
that exit 75 is instrumentation, not reader RED.

Use only the authenticated original capture
`/private/tmp/crystal-click-w263-multichunk-baseline.b1p2QS`, not another
similarly named temporary capture. Its summary and native manifest hashes
and all three protected specs still match the previous checkpoint. Per-cell
persisted layout records identify v1/v2 and two buckets on every mark;
first/full and later/empty statistics and ordinary String metadata are
separate from the shared-data profile. Root checked these records before
authorizing production edits.

The causal hypothesis is the finite role-schedule gate, not a missing codec.
Existing callback bindings, bucketed MAP codecs and Advanced v2/v3 prepared
owners already represent these layouts. Risk is CAUTION; rollback is the
anchor above. Initially authorize only
`src/crystal_click/compact_json_object_role_schedule.cr`: admit v1/v2 with
the two-bucket boundary without changing existing v0 MAP/v3 CHUNKED cells.
Do not change framer/materializer/decoder behavior without a further
discriminating RED and an updated boundary. MRK3 bucket/advanced framing,
recursive/public/offline JSON, compressed marks and Compact writing remain
outside this transition, not outside the full active goal.

Execution order and DoD:

1. Preserve the eight-cell native spec unchanged. Root has observed its RED;
   Luna engine owner makes the bounded schedule change, then root reruns it.
2. Luna test owner adds only a separate native/adversary fixture and spec:
   assert actual prefix versions, callback rosters and empty buckets; poison
   late structural metadata with valid transport and verify EOF refuses
   before publication; keep well-framed inner shared semantics deferred until
   the affected mark is selected. Add exact existing-profile/MRK3 refusal
   controls and explicit budget/owner checks where the reused boundary needs
   them. Tests must not infer saved-pair coordinates from column-local offsets.
3. DoD commands are guarded serial DEBUG and RELEASE `crystal spec` runs of
   the previous exact 43-path/251-example cohort, the unchanged eight-cell
   spec and the new adversaries. Expected: zero failures/errors/pending and
   stock literal rows/Float64 bits for EOF-first, single, cross-mark and full
   reads. Run the authenticated 48-cell root diagnostic: expected 36 passes
   and 12 explicit MRK3 non-MAP refusals, not full-matrix GREEN.
4. Root hostile review independently inspects production and source grammar,
   runs the commands, and reverses only the schedule change in an isolated
   copy to require the same eight-cell capability RED with existing controls
   passing. Any genuine new EOF acceptance or codec failure is investigated
   before closure. Keep protected specs/capture files unchanged; format/diff
   checks and an exact-path atomic local commit follow the observed DoD.
   No push or performance/full-goal completion claim.

### Measured MRK3 refusal regression and narrow containment

The live schedule-only diagnostic (root tool `da622c`) has 36 passing cells,
but the four MRK3 MAP_WITH_BUCKETS cells now report CorruptPartError for a
duplicated sizes callback. The other eight MRK3 non-MAP cells still report
UnsupportedFormatError. Both shared buckets emit the same logical MAP roles;
the single-MAP tape walker accepts bucket zero before rejecting bucket one.
The earlier hypothesis that named Tuple fields would cause an earlier
Unsupported role refusal is refuted by the actual bindings and native run.
No prepared context or value escape was observed, but the declared refusal
boundary is not preserved by the schedule change alone.

Expand production ownership only to the existing MRK3 guard in
`src/crystal_click/compact_static_json_bulk_column_reader.cr`: refuse all
non-MAP SharedData versions before body capture, rather than just Advanced
versions. Risk remains CAUTION, rollback remains the anchor above, and the
unchanged native matrix guard spec is the discriminating RED/GREEN check.
Do not add bucket framing or change codecs/materializers. Final DoD still
requires all twelve MRK3 cells to fail explicitly as UnsupportedFormatError
without prepared publication, while all 36 admitted cells and the exact
Debug/Release cohort pass. The first new adversary run's eight roster errors
occurred in fixture inspection before the reader expectation; correct that
instrumentation separately rather than changing reader behavior.

## Root String-v1 profile and EOF extent checkpoint — qualified within scope

Qualification over `5da83124018ba422f04e575cfcd318720901906f`: the exact
43-path cohort passes 251 examples in each final serial DEBUG and RELEASE run
(tools `1d2a1c`, `841395`), zero failures/errors/pending. Production and
source/test/script seals are unchanged across both runs and the final
diagnostic. The authenticated original 48-cell diagnostic (tool `3bc5d0`,
exit 1) has 48 physical-layout/native-literal successes, 28 passing root cells
and exactly 20 explicit UnsupportedFormatError cells. Its nonzero exit is an
expected remaining-capability signal, not a full-matrix GREEN.

The admitted cells are Object/Dynamic v1, v2 and v3 MAP on plain MRK3/MRK4,
plus v3 ADVANCED_CHUNKED on plain MRK4, each with String-v0/v1 and
Variant-BASIC/COMPACT. Twelve MRK3 non-MAP cells remain explicit refusals;
eight MRK4 MAP_WITH_BUCKETS/ADVANCED cells stay in their separate pending RED.
All admitted cells match independent native root rows and Float64 bits for
EOF-first, single-mark, cross-mark and full reads. This is internal root
qualification, not recursive, public, offline or writer admission.

Root JSON ordinary String-v1 is selected from authenticated propagated
serialization metadata; Object shared MAP/Copy String-v0 remains separate.
A new own-file extent guard runs after existing preflight and before prepared
state publication, only for Complete/WithSizeStream ordinary owners. It scans
borrowed LE UInt64 lengths with subtractive payload exhaustion, without
decoding values or charging captured bytes again. Dynamic SharedVariant's
outer String envelope is ordinary; its inner BinaryValue remains deferred.
The guard does not prove occurrence cardinality: extra zero lengths may pass
EOF preparation. PrefixOnly recursive consumers are unchanged.

Root rejected the first validator candidate: imposing logical role suffixes
on native callback names caused two errors in thirteen unit tests (tool
`2d36b6`). Pairing now uses adjacent owner/path/logical-role bindings, while
checking each canonical callback name separately. The corrected cohort
passes all thirteen unit and six native adversary examples. A final copy-only
profile reversal restores fourteen profile failures (tool `b01ed4`); removing
only the materializer guard call restores four native EOF no-raise failures,
with all thirteen direct validator and both native controls still passing
(tool `4f2574`). Root adversary ROBUST within this finite extent/profile scope;
Luna's same-lineage source review is correlated, not independent evidence.

The original 504-file capture, two sibling capture manifests and three
protected specs remain unchanged. See
[String-profile evidence](../.landmark/evidence/compact-static-json-string-profile-w263.json).
Refresh after production/test/profile/capture/compiler/consumer drift or
scope widening. Next: the separate eight-cell MRK4 shared-layout RED, then
remaining MRK3 layouts and recursive/public/offline qualification. Compact
writing needs its own physical coordinator; types, MV/projection composition
and subsequent performance remain open. Goal ACTIVE; local atomic commit
only, no push or speed-parity claim.

### Transition anchor and causal history

Anchor: `5da83124018ba422f04e575cfcd318720901906f`. The original baseline
capture at `/private/tmp/crystal-click-w263-multichunk-baseline.b1p2QS` is
unchanged: 48 parts, 504 regular files, 751082 bytes and 384 native row
literals. Root ran the new authenticated root-only diagnostic against that
anchor (tool `c7c202`, exit 1): every physical layout/native literal check
passed; 14 cells passed EOF-first, single, cross-mark and full reads, while
34 had capability or decoding errors. All existing String-v0 MAP profiles
and String-v0 MRK4 ADVANCED_CHUNKED profiles passed. Their 14 String-v1
siblings failed as CorruptPartError, not missing physical files. The remaining
20 cells hit explicit shared-layout refusals. This diagnostic is not public,
offline, recursive or writer qualification, and its nonzero exit must not be
called a full matrix GREEN.

The current hypothesis is metadata-to-profile selection, not a missing String
codec: `CompactSerializationProfile` searches nominal descriptor children for
String/Dynamic, while JSON has an empty child roster and keeps typed paths in
its Object declaration. Native propagated String-v1 root rosters contain
`root.label.size`, `root.note.SharedVariant.size`, `root.note.String.size`
and `root.sample.SharedVariant.size`. Object shared MAP strings still use the
separate default String-v0 serialization. A direct ordinary-profile assertion
before reading values must distinguish this hypothesis from downstream
callback-order or discriminator-codec faults.

Risk is CAUTION; rollback is the anchor above. Do not broaden role schedules,
recursive/public/offline admission, compressed marks or Compact writing in
this transition. The strongest failure mode is applying the ordinary profile
to shared MAP/Copy strings, or changing non-propagated/nested admission by
accident. Keep the shared profile separate and validate propagated-v1,
non-propagated-v0 and String-v0 controls.

Execution ownership and DoD:

1. Luna inventory owner adds only
   `scripts/check_compact_static_json_root_matrix_w263.cr` and
   `spec/compact_static_json_root_matrix_native_w263_spec.cr`: authenticate the
   exact original capture; qualify 28 existing-layout root profiles and retain
   12 explicit MRK3 shared-layout refusals. The other eight MRK4 MAP_WITH_BUCKETS
   and ADVANCED profiles remain a separately named pending transition.
2. Root first observes the profile assertion/native RED against unchanged
   production. Only then may Luna engine owner edit
   `src/crystal_click/compact_serialization_profile.cr`, with a JSON ordinary
   String profile chosen from authenticated metadata rather than inferred
   physical filenames. Any additional production path needs new causal
   evidence and an updated boundary before editing.
3. DoD: guarded serial DEBUG and RELEASE runs of the new native matrix spec
   plus the exact prior 39-path/189-example root cohort and the protected root
   adversary spec. All requested admitted reads must match stock row literals
   and Float64 bits, without touching the three protected user-owned specs.
   The root diagnostic should then show 28 passing cells and exactly 20
   explicit UnsupportedFormatError cells, not zero failures for all 48.
4. Falsifiers: size-lane grammar corruption must fail before prepared state
   publication; correctly framed unselected BinaryValue corruption must remain
   deferred; propagation=false must not fabricate size lanes; JSON shared MAP
   strings must retain v0. Reversing only the profile fix in an isolated copy
   must restore the specific native/profile RED. Root hostile review, exact
   path/hash/diff checks and an atomic local commit follow the observed DoD.
   No push and no memory/performance or speed-parity claim.

### Causal EOF String-size extent RED — bounded guard prerequisite

After the one-class profile correction, the focused native matrix passed
41 examples and the authenticated diagnostic reached 28 admitted cells, with
20 explicit shared-layout refusals. Reversing only that correction in an
isolated source copy restored the same 14 profile-assertion failures. These
observations do not yet close this transition: the new three-case adversary
run (tool `542356`, exit 1) has one genuine failure. Replacing the first
late-mark `root.label.size` UInt64 with MAX preserves the authenticated MRK4
callback boundaries, but EOF preparation accepts it. The deferred inner
SharedVariant-tag and synthetic propagation-false controls passed.

Root inspected the causal seam: MRK4 captures named callback extents, while
`ObjectDocumentInlineBodyMaterializer` treats zero-prefix ordinary size/data
lanes as opaque buffers. The selected decoder checks lengths only when values
are requested. Pinned upstream `SerializationString.cpp:963-1002` writes
position-independent UInt64 lengths followed by exactly their total payload
bytes. This is an extent relation, not a reason to eagerly decode values.

The additional authorized production surface is one new class,
`src/crystal_click/object_document_string_size_body_validator.cr`, and its
bounded call in `src/crystal_click/object_document_inline_body_materializer.cr`
and its integration require in `src/crystal_click.cr`.
For Complete/WithSizeStream callers only, validate ordinary typed,
typed-Dynamic and root-Dynamic String roles using the already-matched owner,
path and adjacent logical size/data bindings. Require whole UInt64 words and
exact total payload extent; reject missing, foreign or mismatched pairs before
streams/prepared state are returned. Exclude shared MAP and advanced Copy
owners. The scan borrows previously captured and budgeted bytes, creates no
value/string buffers, and must not charge those bytes a second time.

This guard certifies byte grammar and total extent only. It does not derive
String entry counts from rows, Arrays or Dynamic discriminators; cardinality
and inner BinaryValue semantics remain selected-decoder obligations. Extra
zero lengths are not promised detectable by this guard. Do not expand this
prerequisite into recursive cardinality admission or new shared layouts.

Risk remains CAUTION with rollback at `5da8312`. Add overrun and underconsumption
controls and a later-mark Dynamic SharedVariant size mutation to the owned
adversary spec, plus direct pairing/empty/grammar tests in
`spec/object_document_string_size_body_validator_w263_spec.cr`. Observe the
native adversary RED before implementing the guard. The same serial DEBUG and
RELEASE root cohort, new native/profile/adversary specs, direct guard tests and
protected root adversary form the DoD. Retain the held-out eight-layout RED
outside this commit and rerun the existing-profile controls after the guard.

Root observed the extended native RED before guard implementation (tool
`409db2`, exit 1): six examples, four failures, zero errors/pending. MAX,
`[7,6]` overrun, `[5,6]` underconsumption and a positive captured late-mark
Dynamic SharedVariant outer-size mutation all fail specifically because EOF
preparation raises nothing. Both semantic-deferral and synthetic propagation
controls pass. The Dynamic mutation reads its dense source size vector rather
than guessing its entry count from the mark's two outer rows.

Return pointer: after this profile transition, resume the eight MRK4
MAP_WITH_BUCKETS/ADVANCED candidates. Root already observed their genuine
role-schedule RED (tool `76f277`, eight examples, eight UnsupportedFormatError
errors). MRK3 bucket framing, recursive/public/offline JSON, Compact writing,
MV/projection parity and the subsequent performance goal remain open.

## Bounded COMPACT Dynamic frames in MRK3 MAP — qualified within the named stock witness

Anchor: BASIC/NULL checkpoint `af32c8dfc7fb083c0c5de6144c0675376056deaa`.
At that anchor, the MRK3 MAP framer rejected the valid COMPACT mode word. This
slice moves only the named Object-v1/Dynamic-v1/MAP, plain-MRK3/String-v0 root
from guard-only to admitted after native RED/GREEN; other JSON layouts,
String-v1, compressed marks, recursive/public/offline JSON and Compact writing
remain rejected or pending. Memory/performance and MV/projection work are not
part of this change. The full objective remains ACTIVE.

Terminology boundary: Compact is the physical part layout; COMPACT here is the
Variant discriminator encoding inside that part. Qualifying the latter neither
creates a Compact writer nor admits every Compact type/layout combination.

Pinned upstream `MergeTreeDataPartWriterCompact.cpp:174-205` calls the body
serializer once per column granule. `SerializationVariant.cpp:326-500` emits
one positive COMPACT frame: row-count VarUInt, then ROW_TAGS (format 0) with one
tag per row, or UNIFORM (format 1) with one tag for every represented row.
Zero rows emit no discriminator body but still visit every arm callback. This
is a source grammar anchor, not source/runtime revision identity.

Risk is CAUTION; rollback is the clean checkpoint above. The likeliest failure
is counting physical tags instead of represented rows, dropping zero-count
arms, or consuming the following MAP callback as part of a malformed frame.
Keep the existing shared budget and discriminator validator. Inspect exactly
one frame in the borrowed remaining tape, require the exact mark row count,
consume only that frame extent, and count arm occurrences without a new tag
vector. NULL 255 never indexes an arm, but every represented row is charged.
EOF-first requests must complete structural validation before publishing
prepared state. Arbitrary deletions that yield another valid MRK3 tape are
not promised detectable; tests pin specific malformed grammar and boundaries.

Execution order and ownership:

1. Luna capture owner changes only
   `scripts/probe_compact_json_mrk3_null_w263.rb`: add opt-in `--frame-witness`
   with a distinct manifest version and preserve the default four-row capture.
   Root captures fresh six-row BASIC/COMPACT parts in
   `/private/tmp/crystal-click-w263-mrk3-frame-witness.GLQMkU`: three two-row
   marks containing String/NULL, NULL/NULL and String/String. Authenticate
   native values, part inventories and independently observed raw mark bytes.
2. Luna test owner adds
   `spec/support/compact_static_json_mrk3_compact_w263_fixture.cr`,
   `spec/compact_static_json_mrk3_compact_native_w263_spec.cr` and
   `spec/compact_static_json_mrk3_compact_w263_adversary_spec.cr`. Generalize
   only the old NULL fixture's explicit expected-grid parameter, preserving
   its two-mark default. Root first runs the new COMPACT positive case against
   unchanged production and requires a genuine UnsupportedFormatError RED.
3. Only after that RED, Luna engine owner may change
   `src/crystal_click/compact_json_object_map_tape_framer.cr`. The test owner
   may then change only the old NULL adversary's genuine COMPACT refusal
   expectation to the new positive capability. No other production owner or
   protected user spec changes. Root independently reviews and runs commands.
4. DoD: guarded serial `crystal spec` runs of the new native/adversary pair,
   old five NULL cases, 155 affected cases, 19 prior native cases and the
   three unchanged original native roots, in both DEBUG and RELEASE. Use
   explicit original/NULL/new COMPACT evidence-root environment variables,
   `CRYSTAL_WORKERS=1`, `--single-module --threads 1`, and the existing
   `run_safe.sh /opt/homebrew/bin/crystal 180 12288` resource guard. Expected
   signal: zero failures/errors/pending, full/single/cross-mark and EOF values
   matching native literals; exact prefix and callback extents, including
   empty arms and the following 16/0/0-byte MAP callbacks.
5. Falsifiers: unknown mode/format, zero or mismatched frame rows, mixed and
   uniform out-of-roster tags, and a late EOF-first malformed mark must refuse
   as CorruptPartError before prepared publication. Expected body-only logical
   node/element deltas, including three prefix lookups, are 20/19/21 for the
   three marks. A copy-only undercharge mutant must fail an exact budget gate.
   Format/diff checks and hostile root review precede an exact-path local
   atomic commit; no push. Refresh on source, profile, fixture or consumer drift.

Observed pre-change gate: root authenticated both fresh native parts and ran
the new COMPACT positive case against the unchanged `e4b8c6cb...` framer.
Its BASIC sibling passed EOF/prepared control first. The COMPACT case then
raised the intended UnsupportedFormatError at `parse_root_dynamic!` (tool
`185eb9`, exit 1; one example, zero failures, one error). This is a capability
RED, not a compiler, fixture or native-value mismatch. Production work is now
authorized inside the one-class boundary above; admission required GREEN.

Observed qualification: the six-row stock COMPACT sibling now passes EOF-first,
single-mark, cross-mark and full-value reads. Independent prefix-only raw probes
pin the mixed frame `02 00 01 ff`, uniform NULL frame `02 01 ff` and uniform
String frame `02 01 01`, with prefix lengths 46 and canonical String index 1.
All eight body bindings retain their source order, including both zero-count
Dynamic arm callbacks and the following MAP sizes/paths/values. Exact body
extents are `[2,6,4,0,6,16,0,0]`, `[2,6,3,0,0,16,0,0]` and
`[2,6,3,0,11,16,0,0]`. Body-only logical node/element deltas are 20/19/21;
these include three prefix lookups and are not RSS or performance measurements.

Root's seven-example focused DEBUG run and exact 39-path regression cohort
pass: 189 examples in each serial DEBUG/RELEASE mode, zero failures/errors/
pending. The cohort includes the old five NULL cases, 155 affected cases,
19 prior native cases and all three unchanged original root oracles. The
older four-row stock COMPACT sibling also passes its refreshed positive case.
Unknown mode/format, zero/short/long frame rows, mixed/uniform tag 254 and
later all-NULL corruption refuse before prepared-state publication. A separate
compressed-frame corruption confined to the final root mark leaves mark 0
physically readable but refuses EOF-first preparation.

In a copy with identical tests, changing only uniform-frame charging from all
represented rows to one physical tag makes the exact all-NULL budget gate fail
(19 expected, 18 observed), while the other six controls pass. Production never
contained that mutant. Initial compiler/iterator/error-message test corrections
were instrumentation faults, not capability evidence. Root adversary ROBUST
within this scope. All 504 original capture files, both sibling capture pairs,
the three protected specs and source/runtime pins remain unchanged. The
implementation reuses the existing discriminator validator and recursive value
codecs; only the private MAP tape framer changes.

See [COMPACT frame evidence](../.landmark/evidence/compact-static-json-mrk3-compact-w263.json).
Remaining JSON profiles/layouts, String-v1, compressed marks and recursive/
public/offline admission are open. This does not create a Compact writer or
qualify MV/projection composition or later performance. Goal ACTIVE; local
atomic commit only, no push. Refresh after source, tests, profile, native capture,
compiler or consumer drift, or scope widening.

## Prior checkpoint: BASIC Dynamic NULL in MRK3 MAP

Anchor: local CHUNKED checkpoint `87fd164189d31adee3253daaa1e28124d8a9c62c`.
Before this transition, the MRK3 MAP grammar walker indexed every discriminator
byte and therefore classified valid NULL tag 255 as corruption. Pinned upstream Variant
writing/reading skips that sentinel in arm counts while still visiting every
zero-count arm callback. Our downstream discriminator/value codecs already
have that behavior. The same walker admits a 256-arm roster and classifies
unknown mode words as unsupported; reserve the sentinel, distinguish valid
COMPACT mode from malformed mode words, and leave COMPACT capability closed.

Risk is CAUTION: a plausible NULL result could hide incorrect arm counts,
lost empty callbacks, undercharged rows or a shifted following MAP boundary.
Rollback is the clean checkpoint above. Preserve all three user-owned gate
specs and the existing 48-cell capture. Do not expand public/recursive/offline,
shared-data or marks-profile admission.

First discriminator: a separate four-row stock Object-v1/Dynamic-v1/MAP,
plain-MRK3/String-v0/Variant-BASIC part with one non-null String occurrence,
a mixed NULL mark and an all-NULL mark. Authenticate its native inventory,
actual discriminator bytes and ordinary/shared zero-value extents separately
from absent JSON keys. NULL inferred fields are omitted by ObjectDocument;
typed id/label fields remain present. Retain exact full/empty prefix statistics.
Root observed the native reader witness fail on unchanged production before the fix.

Luna owns the separate native Ruby capture runner and new native/adversary
specs plus fixture helper. After that RED, Luna may change only
`compact_json_object_map_tape_framer.cr`: skip NULL before arm indexing while
charging every row, retain all zero-count callbacks, cap the roster at 255,
and distinguish unknown modes (corrupt) from valid COMPACT (unsupported).
Root runs native/build/test commands serially under the existing resource
guard, compares the pinned source, performs hostile review and commits exact
paths locally without push. DoD: the new native/adversary specs and existing
MRK3/MRK4/CHUNKED regression cohorts pass in DEBUG and RELEASE; out-of-roster
non-NULL tags and unknown mode words refuse as CorruptPartError, while valid
COMPACT mode refuses as UnsupportedFormatError. Format and diff checks pass.
The strongest guard is an authenticated all-NULL mark with zero arm extents
and a following MAP sizes lane; no skipped callback or budget reset is allowed.

Root then qualified the separate stock four-row BASIC part with two two-row
marks. Independent complete raw-mark literals pin String's canonical index 1,
NULL bytes `[1, 255]` / `[255, 255]`, full/empty Object and Dynamic statistics,
and exact callback extents. Both zero-count arm callbacks remain present; the
following MAP sizes/paths/values callbacks remain 16/0/0 bytes. Inferred NULL
paths are omitted from returned documents, matching the native row literals.
The native `dynamicType` display is `None`; that runtime observation is not an
assertion about the separately pinned source revision or an ordinary NULL arm.

Five new native/adversary examples, 155 affected examples, 19 existing native
MAP/CHUNKED examples and all three unchanged original stock-root oracles pass
in each serial DEBUG/RELEASE mode, zero failures/errors/pending. Checksum-valid
tag 254, unknown mode 2 and late all-NULL corruption refuse before prepared
state publication. The genuine stock COMPACT sibling still refuses as
UnsupportedFormatError, not corruption. The roster cap is defensive: the
existing prefix parser admits at most 254 ordinary types plus SharedVariant.

The body-only budget witness includes eight callback captures, three charged
prefix lookups and every represented row, including NULL: node/element deltas
are 20 for the mixed mark and 19 for the all-NULL mark. An isolated one-line
mutant that charges only non-NULL discriminator rows fails the exact mixed
budget assertion (20 expected, 19 observed); its other four adversaries pass.
The initial test prediction omitted those three prefix-lookup charges and was
corrected from source, not by changing production. Root adversary ROBUST within
this scope. All 504 files in the preserved 48-part baseline remain authenticated;
the protected specs, source/runtime pins and native manifests are unchanged.

See [NULL evidence](../.landmark/evidence/compact-static-json-mrk3-null-w263.json).
Refresh after source/test/profile/consumer drift. Remaining COMPACT bodies,
String-v1 and other layouts, recursive/public/offline admission, MV/projection
composition and later performance remain open. Full goal ACTIVE; no speed or
full-suite claim. Local atomic commit only, no push.

## Bounded MRK4 ADVANCED_CHUNKED extension — qualified within the named stock cell

Anchor: local MRK3/MAP checkpoint `5605a70259f2a03fe79c050593aee00c669bb62b`.
The unchanged stock `obj_v3_dyn_v3_advanced_chunked_mrk4_s0_variant_basic`
internal example was run with the explicit W263 capture. It fails during the
initial EOF-only preparation at the MAP-only role-schedule guard (tool `81be2e`,
exit 1; one example, zero failures, one `UnsupportedFormatError`). This is a
missing-capability RED, not a compiler, fixture or value-oracle failure.

Risk is CAUTION: plausible values could hide wrong callback coordinates,
premature shared-value decoding or a holder retained across request budgets.
Rollback is the clean local checkpoint above; the three existing untracked
future-gate specs remain user-owned and unchanged. No push, public facade,
recursive site, full 48-cell or speed-parity admission is authorized by this
bounded transition.

The target is the captured eight-row/four-two-row-mark V3/Dynamic-v3 root with
ADVANCED_CHUNKED shared data, plain MRK4, String v0 and Variant BASIC. Its root
has two buckets and two one-row chunks per bucket per mark. Each bucket has
one StructurePrefix callback containing both headers, not one callback per
chunk; each StructureSuffix callback contains two 48-byte records. Empty
bucket callbacks remain events. The complete observed root roster has 30
events (physical slots 12 through 41). Persisted suffix pairs remain in the
original whole-`data.bin` compressed/decompressed coordinate domain.

Design laws for this slice:

1. Create one authenticated `CompactObjectSharedInlineCoordinateContext` from
   the actual ordered root-site granule shards and the reader's physical
   context. Callback slices carry cumulative path-relative intervals in that
   same context. The context retains original physical shard intervals and
   resolves saved pairs; neither the framer nor a reconstructed lane rebases
   those pairs. MRK4 still requires the complete exact named event.
2. Add a value-free materialization entry while preserving the legacy common
   materializer's default eager behavior. A new sealed one-mark owner prepares
   ordinary streams and `ObjectSharedAdvancedInlinePrepared` from the same
   captured prefix, physical plan, grid, schedule and current budget. It also
   validates the completed source framer's actual named bytes and authenticated
   slices, not only a matching site label, and requires the identical capture
   budget. Its factory accepts source inputs only, never caller-supplied raw
   artifacts, prebuilt streams or a separate holder. No Compact getter exposes
   either.
3. Advanced preparation reauthenticates and prepares the entire selected-column
   window on every `read_marks` request. All mark holders are request-local and
   retain the exact request budget; implicit subsequent calls get new holders.
   Explicit caller budgets remain cumulative. Do not rebind a holder or relax
   its budget-identity check. MAP retains its qualified stream-only cache.
4. Only selected marks decode shared values. The sealed owner may make an
   ephemeral, non-mutating one-mark logical stream view with those decoded
   rows for the existing `ObjectDocumentCodec`; it may not combine a holder
   from source A with streams from source B. EOF/empty requests still finish
   all structural preparation before publishing detached prefix metadata.
5. Preserve full Object/ordinary Dynamic PREFIX/PREFIX_EMPTY statistics and
   frozen path/arm/event rosters. Shared-path Dynamic payloads use their own
   stats-free context. Account the live physical window, framer, ordinary
   streams, all local holders and temporary selected output in the logical
   workspace observer at named phase boundaries. After selected value decode,
   census actual row/entry/path/value owners before retaining them or creating
   the ephemeral defensive stream copy. Check the preparation census before
   publishing detached metadata. This is pre-retention admission, not a
   predecode byte ceiling, a complete decoder-internal transient-peak estimate
   or an RSS bound. Codec node/element/wire counters are work limits, not byte
   units; no raw-wire multiplier or limits-only reservation is admitted.
   Do not add a stock-scalar-only type gate to disguise an unproved memory
   formula. Missing descriptor-census coverage must be reported or narrowly
   accounted rather than silently promoted to a general allocation claim.
   Retained callback slices keep their Compact coordinate context and shard
   buffers live after the physical window is dropped; include that chain and
   count a shared context once. Parsed prefix/plan metadata, recursive type
   descriptors and hash backing storage remain outside this logical census.

Execution plan and ownership:

- Luna engine owner: `compact_json_object_site_framer.cr`,
  `compact_json_object_role_schedule.cr`,
  `compact_static_json_prepared_context.cr`,
  `object_document_callback_body_materializer.cr`,
  `object_document_inline_body_materializer.cr`, and
  `object_shared_advanced_inline_prepared.cr`, including completed-source
  authentication and raw-holder ownership accounting.
- Luna reader owner: `compact_static_json_bulk_column_reader.cr`, using the
  source-only prepared-mark factory and request-local Advanced lifecycle.
- Luna prepared-mark owner: the new
  `compact_static_json_advanced_prepared_mark.cr`. Prefer an isolated copy
  inside this owner to widening `ObjectDocumentCodec` or exposing streams.
- Luna test owner: new MRK4 chunked native, adversary, budget, framer and sealed
  mark-owner specs plus a separate `spec/support` fixture helper. Existing
  native capture files, literal oracles and future-gate specs are not edited.
- Root: require-list integration, source comparison, guarded serial execution,
  hostile self-review, documentation/evidence and exact-path atomic commit.

DoD: first execute the new focused discrimination specs against the unchanged
production baseline. Then, under the existing serial `run_safe.sh` guard and
explicit `CRYSTAL_CLICK_W263_EVIDENCE_ROOT`, run those specs, the 23-path
155-example MRK3/MRK4 affected cohort, and the six-path eight-example native
cohort in DEBUG and RELEASE. The original filtered V3 internal example must
pass in both modes without changing its literal/statistics oracle. Format and
`git diff --check` must pass. New cohort counts are evidence only after actual
execution; full-suite or matrix GREEN is not inferred from this DoD.

Required hostile discriminators: EOF preparation followed by a second
implicit-budget read; a checksum-valid well-framed invalid inner shared value
accepted by preparation but refused only when selected; a late structural
corruption refused even by an EOF/empty read; actual callback ordering and
empty/multi-header extents; original-coordinate and foreign-owner rejection;
fully consumed but unfinished source refusal; forged body-role refusal with
unchanged callback names and bytes; and a calibrated finite budget under which
preparation and selected marks pass separately but their aggregate refuses. A
per-mark budget-reset ablation must falsify the final aggregate assertion while
preserving the same budget object and the positive calibration controls. A
well-typed external constructor call combining source-A ordinary streams with
a source-B holder must fail at private access, separately from runtime source
controls. No value cache, caller raw-artifact minting seam, or skipped EOF work
may be used to make these pass.

Observed closure (2026-10-11): VERIFIED / root adversary ROBUST within this
stock root. Root ran the five-path focused cohort (11 examples), the 23-path
affected cohort (155 examples), and the six-path native MAP cohort (8 examples)
in each serial DEBUG/RELEASE mode, zero failures/errors/pending. The unchanged
original V3 filtered oracle passes one example in each mode. Formatting and
diff checks pass; the three user-owned future-gate specs retain their hashes.

Root also executed the well-typed cross-source constructor witness: production
fails specifically at private `new`; an isolated copy removing only initializer
privacy type-checks that identical call. The finite-limit-only same-object
counter-reset ablation preserves calibration, EOF and per-mark controls but
fails the final aggregate refusal with no exception. Neither attack changes
production. Source substitution with the same budget, unfinished capture,
forged caller roles and a pre-bound conflicting role schedule refuse at runtime.

Before closure, the source validator's premature schedule lookup and finished
MRK4 cursor query were repaired. A test-copy remap initially updated outer
marks and suffix pairs but missed PathsMarks, metadata and SubstreamsMarks
pointers; its resulting frame-boundary error was an instrument failure, not
evidence of deferred value validation. The corrected helper verifies every
saved pair's logical position and all physical slot intervals after reopen.
The checksum-valid invalid inner Copy tag then prepares at EOF, leaves a later
selected mark readable and refuses only when its poisoned mark is selected.

This qualifies three named internal roots, not the complete 48-cell matrix,
public selected-column/offline composition, nested JSON consumers or other
profiles/layouts. The retained-owner census includes captured Compact shards
but retains the exclusions above. Failed operations must be discarded; parts
must remain quiescent. No predecode allocation ceiling, transient-peak/RSS,
thread-safety or performance claim follows. Return pointer:
[CHUNKED evidence](../.landmark/evidence/compact-static-json-mrk4-chunked-w263.json).
Refresh on source, compiler, profile, consumer, capture or pin drift and before
widening. Next: valid MRK3 NULL 255 and remaining representations, then the
unchanged recursive/public/offline matrix. Full goal ACTIVE; memory/performance
remains deferred; local atomic commit only, no push.

## Bounded MRK3 MAP extension — qualified within the named stock cell

Anchor: local MRK4/MAP checkpoint `d85572848cfccee65d47ac15e0a849c0fce1cd4a`.
The unchanged stock V1/Dynamic-v1/MAP MRK3 root example was executed with the
explicit W263 capture and failed at reader open with the intended
`UnsupportedFormatError` (tool `51aa74`, exit 1; one example, one error).
This is a missing-capability RED, not a compiler or fixture failure.

Risk is CAUTION: wrong grammar consumption can assign the next callback's
bytes to the current site while decoded rows appear plausible. Rollback is the
clean local checkpoint above; no push or history rewrite is authorized.

The bounded target is the stock eight-row/four-mark
`obj_v1_dyn_v1_map_mrk3_s0_variant_basic` root. It does not admit advanced shared
layouts, recursive static JSON, the full 48-cell matrix or a public facade.
The generic `ObjectSharedPathCallbackSource.with_self_delimited` exact-interval
contract remains unchanged. A Compact-only grammar transaction may borrow the
unlabelled remainder, but commits only the parser-observed consumed prefix;
exceptions and invalid extents do not advance the cursor. MRK4 still requires
the entire exact named event. Fixed Variant/LowCardinality prefixes remain
eight bytes; zero-occurrence body callbacks may consume zero bytes but must
still traverse the schedule. No physical MRK3 substream names are fabricated.

Execution plan and owners:

1. `compact_json_object_site_framer.cr`: add the transactional grammar seam and
   MRK3 fixed extents. `object_document_inline_plan_reader.cr` and
   `object_shared_path_codec.cr`: retain complete Object/Dynamic prefixes using
   existing codecs' input offsets, not the unconsumed tail. The bounded consumer
   inventory is `rg -n 'ObjectDocumentInlinePlanReader|decode_prefix_type_with_observer|CompactJsonObjectSiteFramer' src spec --glob '*.cr'`;
   legacy inline consumers remain under the exact source contract.
2. New `compact_json_object_map_tape_framer.cr`: derive root typed, Dynamic-arm
   and shared-MAP body extents from descriptor/occurrence grammar and the frozen
   callback schedule, reusing existing framing validators. No ObjectDocument or
   BinaryValue decoding is used to discover a callback boundary.
3. `compact_static_json_bulk_column_reader.cr` and the root require list: route
   only the MRK3 MAP path through that framer, preserve EOF-first preparation,
   selected-only value decode, one request budget and stream-only caching.

Executed DoD: under the existing serial `run_safe.sh` guard and explicitly set
`CRYSTAL_CLICK_W263_EVIDENCE_ROOT`, run new MRK3 native/adversary and framer specs
in DEBUG and RELEASE, including the existing MRK4/MAP regressions. The final
23-path affected cohort passes 155 examples per mode (tools `4624d6`, `b2441b`);
the six-path native cohort passes eight per mode (`fabd21`, `bc66a9`). All have
zero failures/errors/pending and the native capture is explicitly enabled.
The original filtered V1 internal example must also pass without modifying its
literal/statistics oracle; it passes one example per mode (`0ae90a`, `eeef93`).
Format and `git diff --check` must pass before an exact-path atomic local commit.
This is VERIFIED / root adversary ROBUST within the named stock cell, not a
general MRK3 or full-suite qualification. See the
[MRK3 MAP evidence](../.landmark/evidence/compact-static-json-mrk3-map-w263.json).

The MRK3 request-budget adversary must independently calibrate a finite codec
cap under which EOF preparation and each selected mark pass separately, while
preparation plus all selected marks refuses. It must use fresh default-budget
readers for the controls and aggregate request, so a per-mark budget reset
cannot masquerade as aggregate enforcement. This is a logical codec-budget
claim, not an allocation or RSS bound. The root-owned temporary implicit
per-mark reset ablation fails the aggregate refusal assertion (`9cebfc`, one
example, one failure); the reader is restored byte-for-byte (`84c4b8`) before
the final passing cohorts above.

The hostile audit identifies two deliberate qualification limits. A valid
upstream BASIC Dynamic NULL discriminator (`255`) is not supported by this
MRK3 walker and is currently misclassified as `CorruptPartError`; this is an
unadmitted valid representation, not proof of corrupt source bytes. NULL
support and that exception taxonomy remain required. Shared MAP EOF preparation
validates UInt64 row counts, sorted paths and nonempty VarUInt-delimited outer
String envelopes, not their nested Dynamic semantics. A length-preserving
semantic error inside an envelope can be rejected only on selected value
decoding. Neither limit is hidden behind the passing native cell.

Decisive falsifiers: the first 220-byte MRK3 tape retains only its 38-byte Object
prefix (statistics offset 22), and the complete prefix sequence ends at 102;
later marks retain their own 25-byte Object prefixes. A checksum-refreshed
private copy with an Object-to-Dynamic boundary corruption must refuse before
values; MRK3 tail/truncation and grammar reservation/re-entry probes must refuse.
MRK4 partial-extent, ordering and finite aggregate-budget guards must survive.
If a general role grammar is not yet justified, narrow/reject that descriptor;
never replace the remaining tape with a callback or weaken EOF-first semantics.

The additional body falsifier changes the first shared-MAP size from one to two
without changing tape length, then refreshes LZ4 frames, every global MRK3
coordinate and outer checksums. Its literal anchors are the `[1, 1]` UInt64
size lane at byte 154 and VarUInt length 11 plus `zz_overflow` at byte 170 of
the first 220-byte root tape. An independent authenticated raw-tape probe
established these bytes (tool `3693a1`, one example, exit 0). The earlier manual
byte-152 estimate was refuted: the Float64 occurrence is carried by a
SharedVariant String envelope, not an eight-byte ordinary Float64 arm. Keep
the prefix-boundary and body-size adversaries separate. Both copy helpers
reach the existing reader's intended MRK3 refusal after physical reopening
(tool `d57fc3`, three examples, three unsupported-layout errors); this verifies
the mutation setup, not the new reader capability.

## Factual anchor and scope

The baseline admits static Compact BinaryBulk and context-owned Compact Dynamic
columns with plain adaptive marks. `BinaryDataType` can represent root JSON and
JSON beneath Array/Tuple, but representation is not physical admission.
`StaticBinaryBulkColumnDeclaration` and `BinaryBulkPhysicalPlan` reject JSON;
`CompactDynamicBulkPrefixTraversal` also rejects JSON before traversal. The
Compact facade dispatches only static and Dynamic readers. Its static batch
adapter does not install a generic JSON-bearing value column.

Existing Object codecs and independently bound recursive JSON sites are reused.
The missing capability is Compact structure-prefix/body/suffix framing and its
connection to the column's Object site context, not a serializer for each
container product. A bound JSON leaf must not be treated as an ordinary opaque
scalar, and a parser-only change cannot qualify it.

Comparison source is the separate shallow checkout
`/private/tmp/clickhouse-w254-upstream.AqeqyC`, revision
`ed30948f095ecb70679986d7d60e27ad770ae27a`. The separately pinned executable is
CH 26.10.1.1201, build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`, SHA256
`bb321871f53f215d1e9d1b72cc4c92473816a10d3d49b715b1e0db1c832a79e2`.
Neither latest-upstream nor source/runtime identity is claimed.

## Admitted baseline, design-sealed target and rejected surface

The existing W262 and Wide qualifications remain unchanged. This document does
not admit new behavior until the native behavioral RED, implementation, focused
regressions and actual capture adversary checks have run.

The target is selected root JSON and already representable recursive Array/Tuple
JSON columns in quiescent Compact LZ4 parts with plain `.mrk3` or `.mrk4` marks.
Reuse existing typed paths, inferred Dynamic paths, SharedVariant envelopes and
shared-data value ownership. Bind each JSON/Dynamic site independently even when
two sites have the same nominal SQL type. Empty and unequal child occurrence
grids are required witnesses, not optional optimizations.

Persisted Object V1/V2 MAP and V3 MAP, MAP_WITH_BUCKETS, ADVANCED and
ADVANCED_CHUNKED are all target layouts. Compact does not force MAP. The
implementation must have a general shared-layout boundary; an easier MAP-only
route must not replace the reachable source layouts. Qualification at closure
must name the actual executed matrix rather than extrapolate to all products.

Preserve the current homogeneous effective BinaryBulk profile boundary. String
v0/v1, enabled nested propagation and Variant BASIC/COMPACT are matrix axes;
arbitrary mixed per-node effective profiles remain a separate required track.
Native-only Object STRING/FLATTENED, unknown wire versions, changing frozen
rosters and missing or conflicting site identities remain hard errors.

Compressed Compact marks, Compact writing, non-BASIC Map layouts, remaining
aggregate/SAF/QBit/Geo physical products, native MV SQL/triggers/freshness and
parent projection-manifest authentication are not admitted by this slice. These
remain work toward the original goal, not exclusions from that goal.

## Source-backed design laws

1. Container recursion carries physical context, not only child values.
   Array changes parent-row to element-occurrence coordinates; Tuple retains
   separate field sites. Dynamic actual arms have their own selected occurrence
   grids. No JSON site may borrow another site's structure or row count.
2. Compact freezes the sample's topology for a part. Each granule creates fresh
   serialization state and executes prefix(sample), body(actual slice), suffix.
   Statistics can differ between granules; the frozen wire version, path/arm
   roster, bucket configuration and physical site identity cannot drift.
3. Object structure precedes sorted typed paths, sorted Dynamic paths and shared
   data. V1's compatibility count, V2 framing and V3 shared mode/bucket metadata
   remain owned by the existing Object structure codecs.
4. V1/V2 shared data use MAP. V3 selects the configured layout; Compact retains
   configured buckets even when shared data is empty. Both regular and zero-level
   settings must be controlled when creating stock test parts.
5. ADVANCED_CHUNKED Compact is stream-then-chunks, not Wide chunk-then-streams.
   Its structure/data/path metadata and copy streams must be reconstructed using
   the actual Compact callback schedule before existing logical Object decoding.
   The fixture must contain multiple chunks in a mark to discriminate the two.
6. `.mrk3` starts one top-level-column window; `.mrk4` records stream-getter
   callbacks. Empty children still execute relevant serializer callbacks. A
   canonical stream inventory alone is not the observed callback order.
7. Context preparation and complete selected-column grid validation happen
   before publishing a reader or invoking a user callback, including EOF-first
   and empty selections. Do not silently fall back to another codec or backend.
8. Reuse existing codecs, declaration owners and public facade semantics.
   BinaryJsonRow/BinaryValue is the internal recursive value seam, not a new
   requirement for every public carrier. Preserve root ObjectDocument,
   Array(JSON) ObjectDocument arrays, recursive StorageColumnValue and legacy
   scalar/String/Variant APIs. New owners are one class per file, with an
   explicit physical-framing responsibility rather than per-wrapper serde.
9. Preserve checked logical budgets and account live reader state plus temporary
   normalization ownership. This is not allocator/RSS accounting, cross-part
   cache qualification, lazy access or a performance optimization.
10. Static Object sites beneath Array/Tuple receive the same Compact prefix
    statistics settings as the root. Parse their full PREFIX/PREFIX_EMPTY
    structure, not the stats-free inline Dynamic-JSON prefix. Preserve the
    statistics offset and validate the complete bytes; differing per-granule
    statistics do not constitute frozen-roster drift.

Decisive source anchors at the pinned revision:

- `SerializationArray.cpp:255-328,352-394`: recursive paths, state and empty
  child callbacks.
- `SerializationTuple.cpp:766-860`: independent child states and recursion.
- `SerializationObject.cpp:299-311,399-429,432-507,904-1032`: versions, shared
  layouts, prefix/body/suffix ordering and frozen paths.
- `SerializationObjectSharedData.cpp:743-937`: Compact four-phase chunked
  layout versus the distinct Wide order.
- `MergeTreeDataPartWriterCompact.cpp:174-206,321-369`: fresh granule state and
  actual mark-getter schedule.
- `MergeTreeDataPartWriterOnDisk.cpp:634-746`: frozen sample and zero-row
  callback inventory.
- `MergeTreeIOSettings.cpp:104-109`: zero-level settings and Compact buckets.
- `DataTypeObject.cpp:180-189`: effective child serialization settings.

## Falsifier roster and execution order

1. Before production changes, build a public-API baseline helper and execute
   fresh stock parts. Native CHECK/schema/literal observations and an ordinary
   UInt64 positive control must pass while root and recursive Compact JSON
   reads produce the existing exact UnsupportedFormatError. Expected caught
   refusals are behavioral RED, not a failed harness process.
2. Target native matrix: six Object/shared choices (V1 MAP, V2 MAP, V3 MAP,
   V3 MAP_WITH_BUCKETS, V3 ADVANCED, V3 ADVANCED_CHUNKED) x plain mrk3/mrk4 x
   String v0/v1 x Variant BASIC/COMPACT: 48 cells. Couple the legacy Object
   compatibility cases to their persisted Dynamic versions explicitly; keep
   the global V1 override off. Validate actual persisted layouts rather than
   assuming requested settings establish the format. A native refusal or
   surprising layout is a discriminator, not permission to delete a cell.
3. Each cell should contain eight parent rows in four two-row granules, typed
   scalar/String paths, learned Dynamic paths and genuine shared spill values.
   Include independent JSON child sites and empty/unequal Array occurrence
   counts. Set the advanced chunk target low enough to expose multiple chunks
   within a mark. Independently specified literals must not be generated by
   the production codec or inferred from the decoded result.
4. After implementation, qualify full/first/middle/last windows, EOF-first,
   public CompactPartTable and TypedPartTable scans and offline column `.values`
   against those same independent values. Retain the UInt64 control.
5. Run focused Object, Compact static/Dynamic, carrier/admission and facade
   regression specs in DEBUG and RELEASE under the unchanged resource guard.
   State exact executed files/examples; do not claim the full suite.
6. Root adversary checks attack native version/roster drift, wrong independent
   child grids, empty callback schedules, chunk order, truncated/missing shared
   streams, foreign site binding and logical accounting. Mutate only isolated
   copies and authenticate the unchanged native originals before and after.
7. Fresh final DEBUG/RELEASE captures must have stable source/runtime pins and
   agree on native bytes and helper semantics. Structural manifests are only
   evidence indexes, not behavior or compatibility proofs.

## Plan, risk and rollback

Risk: CAUTION (serialization, physical topology and public reader admission).
Rollback: the clean baseline commit plus one atomic local feature commit; no
remote/history mutation and no unrelated changes. Root owns the SDD, integration,
heavy guarded builds/native execution, independent source checks and closure.
Luna Max owns disjoint implementation and harness paths. All workers preserve
others' changes and do not launch unguarded or concurrent heavy processes.

Production ownership is the existing Compact normalizer/prefix/context boundary,
an own-file JSON column reader and its facade/admission/carrier wiring. Exact
new owner names and affected consumer inventory are sealed before code changes.
Reuse the existing Object site/grid adapters rather than adding a second value
codec or process runner.

The next sealed production step is coordinate provenance, not JSON admission:

- Retain the whole-file `CompressedFrameIndex` in `CompactMarkIndex` and expose
  saved-pair resolution through `CompactPartPhysicalContext`. Account the
  retained descriptor array in the grid's logical workspace census. Frame
  headers alone do not authenticate payloads; selected detached shard bytes
  retain the existing physical reader's authentication responsibility.
- Add `ObjectSharedInlineCoordinateContext` as the shared callback-provenance
  contract and `CompactObjectSharedInlineCoordinateContext` as a Compact owner.
  Keep `ObjectSharedInlineDataCoordinateContext` as the Wide implementation.
  A Compact path consists of ordered source intervals from detached physical
  shards, with explicit site ownership. Resolve pairs in the original whole
  `data.bin` domain, then narrow to the exact path and callback. Do not rebase
  saved pairs, construct a pretend Wide lane or infer site identity from SQL
  type equality.
- Generalize the context types in callback slices, path streams/tape/codec,
  role read views and the advanced inline decoder/copy layout. The bounded
  consumer search `rg -n 'ObjectSharedInlineDataCoordinateContext|resolve_path_position|local_position_for_absolute|absolute_path_offset' src spec scripts -g '*.cr'`
  found these consumers plus the concrete Wide bucket-decoder constructor and
  W240 coordinate tests. Preserve the concrete Wide API used by those tests.
- A role asks each captured callback for its callback-local pair coordinate.
  Only the final role segment admits its terminal; empty segments and a pair
  inside another site or role must not silently pass. Validate provenance
  bytes without copying/rebasing them into an artificial coordinate domain.
- Root owns the require graph and integration; the coordinate worker owns the
  named coordinate classes, mark index/physical context and enumerated context
  consumers, plus a focused coordinate falsifier spec. This step leaves all
  public JSON admission guards unchanged. Root executes the failing test and
  the existing W240/W259/W262 regression cohort before proceeding.

### Next core implementation seal

The coordinate prerequisite is committed as
`820050f761a7f388d89fbd5a9a1820c304229eec`. The missing internal-reader API RED
permits the next bounded checkpoint; it does not permit public admission.
The keyless prefix and schedule seam are sealed as follows:

- New own-file owners: `object_document_callback_prefix.cr`,
  `object_document_callback_prefix_reader.cr`,
  `object_document_callback_body_materializer.cr`,
  `compact_static_json_site_manifest.cr`,
  `compact_json_object_role_schedule.cr`,
  `compact_json_object_site_framer.cr`,
  `compact_static_json_prepared_context.cr`,
  `compact_static_json_bulk_column_reader.cr`.
- Existing affected owners: `object_document_inline_prefix.cr`,
  `object_document_inline_plan_reader.cr`,
  `object_document_inline_body_materializer.cr`, `object_document_codec.cr`,
  `object_shared_advanced_inline_decoder.cr`. The inline callback-order owner
  may gain only the narrow role-provider seam required to preserve its existing
  Wide caller behavior. Root owns `src/crystal_click.cr` and this frontier; the core
  worker owns the named implementation files. Root owns integration/requires,
  native-literal specs, serial test execution and final review; test changes
  need a separate ownership assignment and must not relax the literals.
- Extract a keyless common parsed prefix owner. The old inline prefix retains
  its real `BinaryDynamicJsonLeafKey`; its PrefixMap and child Dynamic maps
  remain keyed only by actual Dynamic sites. Static IDs must never be fake
  Dynamic arm keys. The shared builder accepts an explicit statistics context:
  old inline parsing remains prefix-only, while static Compact reads preserve
  complete structure/statistics bytes and offsets. Do not duplicate value serde.
- Extract shared role materialization from the existing inline materializer.
  A Compact provider must bind the actual full mrk4 roster and grammar-consume
  mrk3 tapes, including empty callbacks, full prefix/body/suffix lifecycle and
  stream-then-chunks order. Do not feed an invented Wide event registry or
  contiguous coordinate lane into the old callback-order algorithm. Advanced
  bucket/Copy decoders consume the original site-owned piecewise coordinates.
- The first internal GREEN is the existing test over three native root JSON
  version/layout witnesses, including V3 ADVANCED_CHUNKED with multiple chunks
  and full statistics. All selected marks prepare before EOF-first returns.
  Root runs the guarded test and the affected legacy Object/Compact regressions
  before widening to internal recursive Array/Tuple coverage. The full 48-cell
  recursive/public/offline target remains mandatory, not replaced by this
  checkpoint. Facade and OfflineColumnValue admission changes are not yet
  authorized; the static/Dynamic public rejection guards stay intact.

The bounded consumer search is
`rg -n 'ObjectDocumentInlinePrefix|ObjectDocumentInlinePlanReader|ObjectDocumentInlineBodyMaterializer|ObjectSharedAdvancedInlineDecoder' src spec -g '*.cr'`.
It identifies the inline path codec/tape callbacks, Object codec loader,
callback-order owner, advanced decoder and the existing W240 framing/tape
regressions. Preserve those callers; any additional shared-owner edit requires
an explicit inventory and seal rather than silent scope growth.

### Parser-owned callback-source extension

Root's consumer/source inventory establishes a circular dependency in the
preframed tape API: `take(name)` needs the next event offset, while Compact mrk3
discovers that offset by parsing the current prefix. The existing Compact
cursor already exposes prepaid borrowed remainders and checked parser-offset
commit. The exact, already-preframed source checkpoint below does not implement
the separate Compact grammar/source contract; public admission is still rejected.

- Add `object_shared_path_callback_source.cr`. Expand existing owners only in
  `object_shared_path_tape_reader.cr`, `object_shared_path_codec.cr`,
  `object_shared_path_json_tape_codec.cr` and `object_structure_codec.cr`.
  These are core-worker paths in addition to the preceding seal. No change to
  `compact_binary_bulk_granule_cursor.cr` is required by this contract.
- `with_self_delimited(name, parser)` borrows input and receives the parser's
  exact consumed count. The preframed reader must validate name/order/start
  before invoking the parser, pass only the current event span, and commit
  only after successful exact consumption. A failed parser, negative count,
  partial event or out-of-span count must not advance the tape. Same-source
  parser re-entry, including legacy and fixed reads, rejects before consumption;
  this is a single-owner reservation, not concurrency synchronization.
- `take_exact(name, size)` enforces the complete fixed callback extent;
  discriminator and LowCardinality prefixes still require exactly eight
  bytes. Empty callbacks remain explicit events. No unconstrained `take(name)`
  is introduced for an unlabelled mrk3 tape.
- The Compact owner uses the existing complete-granule precharge once, borrows
  from its cursor, commits only grammar-observed bytes, and binds each logical
  role to its retained site. Named mrk4 begin/finish checks must reject wrong
  roles and trailing bytes. Body slices need grammar-derived or already
  validated exact boundaries too; the common slice accessor must not become a
  shortcut that consumes the remaining mrk3 tape or invents Wide offsets.
- Thread the source through the already sealed Object prefix consumers and
  the JSON-tape body capture seam. Compact supplies its own role schedule;
  existing inline/Wide consumers retain their event registry and order. Static
  IDs remain keyless, while actual Dynamic JSON leaves retain real scoped
  `BinaryDynamicJsonLeafKey` values.
- `ObjectStructureCodec.read_with_statistics_offset` may gain a defaulted
  descriptor-relative depth argument. Existing one-argument callers preserve
  depth 1; nested callers must not reset or skip the current depth guard.
  The complete statistics context must also reach the existing full Dynamic
  prefix codec when inherited PREFIX/PREFIX_EMPTY settings require it. Retain
  explicit NONE contexts for separate per-path embedded serializations rather
  than applying complete-prefix parsing indiscriminately.

The source anchors for inherited statistics are
`SerializationObject.cpp:432-507`, `SerializationDynamic.cpp:271-326` and
`SerializationVariant.cpp:218-224` at the pinned comparison revision.
`SerializationObjectSharedData.cpp:375-420` independently establishes the fresh
Compact per-path profile with explicit NONE at line 388. Do not infer the same
prefix propagation through LowCardinality: its nested dictionary values are
serialized later from the suffix (`SerializationLowCardinality.cpp:271-312`).
The current 48-cell capture contains no JSON-valued ordinary Dynamic arm, so
that recursive context branch still needs a separate native witness before a
compatibility claim. The bounded additional consumer
search is `rg -n 'ObjectSharedPathTapeReader|decode_prefix_type_with_observer' src spec -g '*.cr'`.

Risk is CAUTION: a relaxed commit could silently hide bytes, while a wrong
statistics context could consume the next callback. Rollback is the existing
coordinate/baseline commits and one exact-path local checkpoint; no push.
Root owns `spec/object_shared_path_callback_source_w263_spec.cr`. Its guarded
DEBUG RED exits 1 at the missing source-contract require before implementation
(`d00936`); this is a missing-API discriminator, not a behavioral result.
The spec now also pins a literal full Object statistics prefix at inherited
depth 3 and refusal at depth 4 under a depth-3 limit without advancing the
callback. Ten source cases, eight lifecycle cases and five generalized-decoder
contract cases now pass with affected W240/W259/W260/W262/W263 regressions in
DEBUG and RELEASE. The unchanged three native root witnesses remain the next
internal-reader gate, not an executed source-checkpoint qualification. No
declaration/facade/carrier admission is authorized.

### Preframed common-prefix checkpoint — 2026-10-11

VERIFIED / root adversary ROBUST within the single-owner, already-framed source
and existing inline-regression scope. The exact 18-file cohort passes 131
examples in each DEBUG/RELEASE mode, zero failures/errors/pending, under the
unchanged serial 180-second / 12-GiB guard. Formatting and diff checks pass.
This is not the full suite or a native Compact JSON reader GREEN.

Own-file callback source, keyless prefix and prefix reader reuse the existing
recursive Object/Dynamic traversal. Independent literal prefixes exercise full
Object statistics, inherited descriptor depth and inferred Dynamic statistics.
Static sites use nil Dynamic keys; actual Dynamic JSON leaves keep their real
scoped keys. Existing Inline callers retain their registry-backed four-argument
advanced decoder path. Both generalized body consumers reject a foreign
physical-plan instance before plan/grid/body access, even when canonical roots
match; successful Complete static body materialization is not qualified.

Root observed behavioral REDs for inherited statistics, lifecycle guards,
caller-budget preflight, three foreign-owner paths and parser re-entry. The
caller-owned node budget is now charged before taking an event. A rejected
nested parser cannot clear the outer reservation; duplicate-name callbacks
remain separate ordered events. A diagnostic-only matcher failure was corrected
separately and is not a second behavioral finding. Correlated Luna review is
supporting evidence; root executed the falsifiers and final mode refresh.

Remaining obligations at the earlier preframed checkpoint:

The bounded MRK3/MRK4 extensions above supersede the exact-extent and complete
statistics gaps below only within their named stock cells; the broader target
and failed-operation/ownership limits are not superseded.

- The current source requires an exact callback extent. A raw mrk3 remainder
  is not admitted. The next Compact framer must accept bounded grammar-observed
  consumption, retain only the consumed prefix bytes and enforce mrk4 exact
  named extents. Existing `ensure_consumed` calls must not accidentally treat
  the remaining whole mrk3 tape as one prefix.
- Complete static Object/Dynamic statistics offsets must reach body metadata;
  the generalized materializer still has prefix-only checks and offsets. Its
  wider signature and early owner refusal do not prove a successful static read.
- Parser budgets and metadata changes are not rolled back. Older TapeReader
  slice/LowCardinality budget failures can occur after event consumption; discard
  the enclosing failed operation, rather than assuming a general retry contract.
- Retained internal arrays remain mutable references, not immutable or linear
  ownership proof. No thread synchronization, allocation/RSS, lazy-access,
  performance, public admission or native compatibility claim is added.

Return pointer: [curated checkpoint evidence](../.landmark/evidence/compact-object-callback-prefix-w263.json).
Refresh the exact cohort and affected falsifiers after source/test/profile/
consumer drift or scope widening. Next: the sealed Compact framer/prepared
reader, three actual native roots including multi-chunk SharedData, then the
unchanged 48-cell recursive/public/offline target. Full goal ACTIVE; no push.

### Executable root-reader continuation — 2026-10-11

Risk: CAUTION. Rollback: prerequisite commit
`300dccb5bc86c6896ce25cc43baaaf859a8decd2`, followed by one coherent local
root-reader commit only after its declared gate passes; no push. The existing
unfinished native specs remain outside the prerequisite commit.

Root refreshed the exact internal-reader missing-API RED at that revision
(`290fa7`, exit 1 at `CompactStaticJsonBulkColumnReader`). This is a compile
discriminator, not behavioral/native compatibility evidence. The pinned
runtime, 48-cell summary and native manifest hashes still match the baseline.

1. **Grammar framing and prefix retention.** Core worker owns the sealed
   Compact manifest, role-schedule and site-framer files. Extend only the
   necessary shared prefix seams in `object_document_inline_plan_reader.cr`
   and `object_shared_path_codec.cr`: parsing returns its consumed count and
   retains that exact prefix span. Preframed sources still require exact
   event consumption; the distinct Compact source bounds mrk3 grammar counts
   and mrk4 named extents. Preserve same-source parser reservation. Consumers
   are inventoried with `rg -n 'with_self_delimited|take_exact'` over those
   prefix owners, TapeReader/JsonTapeCodec/InlinePrefix and the source spec:
   two self-delimited production call sites plus fixed discriminator/LC lanes.
   Guard: a prefix cannot swallow body bytes or discard named trailing bytes.
2. **Complete body metadata.** Core worker owns the sealed common body
   materializer and the indispensable existing materializer/Object codec seams.
   Preserve actual Object/Dynamic statistics offsets instead of assigning the
   end of a Complete prefix. Root's three stock-literal cases must decode via
   existing value serde and original site-owned coordinates, including real
   multi-chunk SharedData; no fake Wide registry or per-layout value decoder.
   Guard: prefix-only Inline callers and their inherited-depth refusals remain
   unchanged in the exact 18-file cohort.
3. **Prepared internal root reader.** Core worker owns the sealed prepared
   context and bulk-reader files. Reuse existing Compact precharge/cursor/grid
   mechanisms once, prepare every selected mark even at EOF, and report retained
   plus active logical workspace to the observer. Root integrates requires and
   executes `spec/compact_static_json_internal_w263_spec.cr` with
   `CRYSTAL_CLICK_W263_EVIDENCE_ROOT=/private/tmp/crystal-click-w263-multichunk-baseline.b1p2QS`
   in guarded DEBUG and RELEASE, followed by the unchanged 18-file cohort.
   Expected: all three root cases, eight literal rows and four marks per case,
   EOF-first validation and workspace assertions pass; zero failures/errors/
   pending. This is finite internal admission, not the full 48-cell target.

Root independently observed the selected native prefix bytes (`e7987a`, exit 0)
after checking the summary/manifest pins and the 10/11/11-file inventories. A
bounded Ruby/Fiddle LZ4 walk accepted 36 frames per file and compared actual
saved mark/roster intervals to the capture report. Object statistics offsets
are 22/21/23 for wire 0/2/4; note Dynamic offsets are 17/16/10 and sample
Dynamic offsets are 16/15/10. The first Object prefix retains `[8,8]` and
`zz_overflow:8`; first note/sample Dynamic prefixes retain `[0,8]` and `[4,4]`
plus `Float64:4`, respectively. These are part statistics, not two-row granule
counts. Legacy later prefixes contain `000000`; wire-4 later prefixes contain
the single empty-statistics flag `00`. The mrk3 sequential prefix ends at byte
102 on the first mark and byte 80 on later marks, before their bodies. This
refutes the earlier granule-derived Dynamic count expectation. The raw probe
checked exact LZ4 output lengths and stored-file SHA-256, not CityHash itself,
value decoding, reader admission or source/runtime identity. Retention tests
must use these observed offsets/tails rather than merely matching JSON values.

Pre-mortem: a convenient raw-remainder or rebased-lane shortcut could produce
correct-looking rows while losing callback/coordinate provenance. Root must
check exact role/extent/grid owners and add a discriminating negative before
claiming root-reader GREEN. Full recursive/public/offline admission, remaining
types/MV/projections and subsequent performance work remain deferred to their
own gates. Source and local inventory agents are read-only; root runs all heavy
commands serially under the unchanged 50%-free, 180-second / 12-GiB guard.

The next CHUNKED metadata prerequisite is separately design-sealed: add
`object_shared_chunk_structure_read_span.cr` and a span-returning seam in
`object_shared_chunk_structure_codec.cr`, preserving the existing
`read_split_records` caller contract and budget charges. Each span records the
parser-observed start/end within the one original StructurePrefix callback;
it is not a separate physical callback or a rebased coordinate domain. The
bounded `rg -n 'read_split_records' src spec -g '*.cr'` inventory finds the
physical bucket decoder and the W240 split-budget spec. Root owns requires,
execution and closure; the source worker now owns only these two production
files. Its initial test-first spec is root-owned for the added counterexamples
and final runs. Before
production edits, root must observe its missing-API RED. The focused DoD is
the new literal two-record span/truncation/budget falsifiers plus the existing
W240 split-budget cases passing in DEBUG and RELEASE; the root-reader gate
still requires all three native cases. Strongest failure: manufactured
one-header-per-callback boundaries hide the actual stream-then-chunks order.
This seam preserves the single callback and exact observed intervals; it does
not admit CHUNKED values or public JSON by itself. Rollback remains `300dccb`.

The span prerequisite is now VERIFIED / root adversary ROBUST within this
metadata seam. Root observed missing-API compile RED before the worker edits;
six independent-literal/span/truncation/budget examples plus the three existing
split-budget examples pass in the final affected 20-file cohort: 140 examples
in each serial DEBUG/RELEASE mode, zero failures/errors/pending. Multibyte
VarUInt controls distinguish byte positions from field/row counts. An actual
caller-prepaid prefix charge survives; the suffix adds once and an exhausted
aggregate byte budget rejects before record nodes. One generic parser retains
the old result capacity and post-preflight allocation point without span
wrappers on the legacy path. The source/test hashes are unchanged across the
two final runs. Separately uncommitted root-reader seams were loaded by the
cohort and are indexed, not included in the narrow metadata commit. See
[the scoped span evidence](../.landmark/evidence/object-shared-chunk-spans-w263.json).
No root-reader case, public admission, physical authentication of a manually
constructed span, full suite, allocation/RSS or speed result follows from this.

The next advanced-reader prerequisite is a structural/value phase split, not
new root admission. Risk: CAUTION; rollback anchor: `8cdd102` with the pending
MAP-reader edits preserved separately. After root observes the new API RED in
`spec/object_shared_advanced_inline_preparation_w263_spec.cr`, the source
worker may factor `ObjectSharedAdvancedInlineDecoder.prepare_inline` and
`decode_prepared`, adding one `ObjectSharedAdvancedInlinePrepared` owner and
only the indispensable inline physical-bucket preparation seam. The core MAP
worker retains the document materializer and static reader ownership; no
overlapping edits or simultaneous builds are admitted. Root has now observed
the corrected, self-contained spec's missing-`prepare_inline` compile RED
(`d6f3c2`, exit 1); the earlier private-helper diagnostic (`15d1cf`) is excluded
from the behavior discriminator. The three production files above are the
source worker's exclusive ownership; the test, requires and execution remain
root-owned.

Preparation must route the exact captured role/pair/slice schedule, preserve
the original authenticated coordinate context and suffix pairs, retain each
parser-local StructurePrefix span, and validate all raw bucket/Copy extents.
One prepared holder covers one outer mark; whole-file EOF qualification
requires every mark's holder before any selected value decode. Neither
`ObjectDocument`, `BinaryValue` nor `advanced_shared_rows` is an admitted
preparation output. `decode_prepared` reuses the existing chunk value serde;
the old `decode` path delegates through both phases without widening layouts.
The holder binds the exact read-operation budget identity; decoding with a
fresh budget must reject before values rather than reset cumulative ceilings.
Cross-operation cached-holder reuse is not admitted by this seam and requires
its own budget-rebinding design. Raw Copy/path data retained for value decoding
must be detached from mutable captured input; post-preparation Copy input
mutation must not change the prepared decode result.

Root's cross-source adversary observed a valid value substitution through a
public raw-artifact `seal` factory (`0b7e58`: expected refusal, no exception;
source A contained `first` and the substituted source B decoded `worst`).
Replacing only Copy was correctly rejected by the existing per-path equality
check; that partial attack does not establish the provenance failure. The
repair admits only a source-input factory, invoking the validated raw parser
before a private artifact-to-holder boundary. The same attack must now fail
compilation on private `seal` access, separately from positive runtime tests.
The negative compile witnesses are selected with `-D w263_raw_state_mint_attack`
and `-D w263_raw_state_constructor_attack`; both must fail with their exact
private-access diagnostic, not an unrelated compiler error. Neither is counted
as a passing runtime example. The partial advanced holder
workspace census is removed rather than promoted to a full accounting claim.

The bounded internal MRK4/MAP staging reader is now VERIFIED / root adversary
ROBUST for `obj_v2_dyn_v2_map_mrk4_s0_variant_basic` only: eight stock rows,
four two-row marks and the exact sixteen-slot root callback roster. Its own-file
manifest/framer/schedule/prepared-context/materializer/reader preserve complete
Object/Dynamic statistics and defer ObjectDocument values until the full
selected-column EOF-first preparation succeeds. The public facade is unchanged.

The final affected 22-file cohort passes 149 examples per DEBUG/RELEASE mode;
the explicit three-path native cohort passes four examples per mode, all with
zero failures/errors/pending. Native literal full/window reads, detached prefix
metadata, late compressed-frame corruption, valid-metadata callback reorder and
finite aggregate-budget controls pass. A temporary budget-reset ablation makes
the finite-budget test fail; the production reader is restored byte-for-byte.
The earlier adversary errors were repaired instrument issues (extra metadata
terminator and an invalid calibration premise), not reader evidence. See the
[bounded MAP evidence](../.landmark/evidence/compact-static-json-mrk4-map-w263.json).

The staging reader shares one request budget across
preparation and every selected mark, including its implicit-budget path.
Prepared raw streams must not be publicly returned: retained owners expose
mutable borrowed slices. A budgeted context decode delegator may return only
newly decoded documents; prefix metadata getters remain detached snapshots.
Standalone workspace observations are estimates, not enforcement of a
combined transient-memory ceiling or RSS. At that MRK4 checkpoint, these guards did not admit MRK3,
advanced shared data, the other two mandatory native roots or public/offline
JSON integration.

The extension discriminators remain separate. MRK3 uses grammar-owned consumed
extents for complete Object/Dynamic prefixes and a role-aware recursive body
walker; the raw remainder is never one callback. The V1 stock witness starts
with a 220-byte tape but a 38-byte Object prefix, statistics offset 22 and an
aggregate prefix end of 102. ADVANCED_CHUNKED MRK4 must keep one StructurePrefix
callback containing multiple headers, prepare every mark before value decode,
and preserve original whole-data suffix pairs. Its same-budget prepared holders
cannot silently survive an implicit fresh-budget call: request-scoped
repreparation or explicit rebinding/accounting needs its own design and test.
The named MRK3 MAP stock cell is now qualified by the checkpoint above.
The advanced multi-chunk extension remains PROPOSED, not native GREEN. The
third mandatory root and the unchanged full 48-cell recursive/public/offline
gate remain open.

The distinguishing test is a well-framed semantic payload error: preparation
accepts its raw extents, then value decoding rejects it. Framing, callback,
roster and saved-pair corruption must instead reject during preparation. A
manufactured relocated-tape test certifies this phase boundary, not native
Compact physical provenance. This prerequisite is now VERIFIED / root adversary
ROBUST within the declared inline scope. Its clean staged-source export excludes
the separately pending MAP reader and prefix seams: five focused examples plus
the existing 140-example affected cohort pass in root-owned serial DEBUG/RELEASE
runs (145 examples per mode, zero failures/errors/pending). Source hashes remain
unchanged; both private-access negative compile guards also discriminate at this
snapshot. Missing-API RED is not behavior evidence. See the
[phase-split evidence](../.landmark/evidence/object-shared-advanced-preparation-w263.json).
The mandatory three stock-native roots and full 48-layout target remain open
until their own gates pass.

Static JSON site identities remain separate from actual Dynamic keys. Offline
materialization must use one logical
budget for retained output plus active physical/normalizer/decoder/carrier
workspace; independent per-stage caps do not establish that invariant.

Harness ownership: `scripts/probe_compact_json_w263.rb`,
`scripts/check_compact_json_w263.cr`,
`scripts/support/compact_json_w263_fixture.cr` and a focused W263 spec. Reuse
`StockPartProbeSupportW191`, its bounded executor, native file inventory and
independent literal assertions. Existing W262 harness inputs remain unchanged.

DoD commands are root-owned, serial invocations of the existing `run_safe.sh`
guard: Crystal helper builds and exact spec cohorts in DEBUG/RELEASE with
`CRYSTAL_WORKERS=1`, `--threads 1`, the existing SDK/link flags and a fresh
task-local cache; then the prebuilt-helper Ruby native probe in baseline and
green modes. The expected signal is the actual baseline refusal followed by
literal-correct public reads for every qualified native cell, passing named
regressions and a root adversary verdict ROBUST within the declared scope.

The strongest failure mode is applying a Wide Object lane order to Compact,
especially CHUNKED and empty child callbacks, while same-codec tests still pass.
The stock-authored multi-chunk/native public-API matrix is the guard against it.
If a probe fails to discriminate, repair the instrument before promoting a
capability. A valid physical mismatch changes the design, not the success bar.

## Ledger and implementation seals

At closure update this banner, `docs/PROJECT_STATUS.md` and `LANDMARKS.md`, then
store a curated source-linked evidence index. There is no root TODO.md or
CHANGELOG.md at the baseline. No memory-folder update is authorized.

Implementation seal: coordinate provenance, complete prefix and advanced
phase-split prerequisites qualified; two bounded internal MAP root cells
qualified. Native RED: qualified within the matrix below. Full native GREEN,
recursive/public/offline integration and final JSON hostile closure remain
pending. Next required discriminator: the stock ADVANCED_CHUNKED MRK4 root,
including actual multi-header callback schedules and request-budget lifetime.
The valid MRK3 Dynamic NULL gap remains explicit. Remaining
types/layouts, MV/projections and measured performance parity remain required
after this finite slice.

Coordinate prerequisite RED: the guarded DEBUG invocation of
`spec/compact_object_shared_coordinate_w263_spec.cr` on the unmodified production
baseline exited 1 at line 44: `CompactPartPhysicalContext.logical_position` does
not exist. This is the expected missing-API compile RED, not a behavioral
coordinate qualification. The spec additionally defines descriptor accounting,
non-contiguous source intervals, foreign-site and callback-boundary rejection,
byte validation, and final versus non-final empty endpoint falsifiers. Detached
shards have a public constructor at the baseline; valid offsets alone do not
authenticate fabricated or foreign-part payloads.

Coordinate prerequisite GREEN: four focused examples pass. The exact 12-path
W240/W259/W260/W262 plus W263 coordinate cohort passes 90 examples in each
DEBUG and RELEASE, zero failures/errors/pending, under the unchanged serial
180-second / 12-GiB guard. Root inspection and the executed negative controls
give ROBUST within the saved-pair/piecewise-path scope, not a Compact JSON read
claim. Binding verifies each shard's exact slot, saved grid interval and
freshly authenticated payload; empty intervals remain distinct. The retained
frame descriptors and shard payload/name owners are counted by logical size,
not allocator capacity or RSS. Only a final callback terminal admits a source
endpoint; pair coordinates alone are not a universal callback-identity theorem.
The exact commands, hashes and limitations are indexed in
[coordinate evidence](../.landmark/evidence/compact-object-coordinate-w263.json).

Core-reader RED: the guarded DEBUG internal-reader test exits 1 at
`spec/compact_static_json_internal_w263_spec.cr:89` because
`CompactStaticJsonBulkColumnReader` does not exist. Its selected stock files
were live-checked against the existing 48-part manifest (504 file hashes).
This is a missing-API compile discriminator, not JSON decoding evidence.
The corrected multi-chunk collector now builds in DEBUG and passes a fresh
48-cell native baseline. This does not close the internal reader RED or admit
any public JSON column.

Current multi-chunk baseline evidence:
`/private/tmp/crystal-click-w263-multichunk-baseline.b1p2QS/summary.json`.
Root's guarded helper build and native baseline both exit 0. Independent live
audit checks all 504 captured file sizes/hashes, the raw runtime pin, 48 actual
successful CHECK results and 384 native literal rows. The same six persisted
triples occur in 32 granules each; UInt64 controls and the complete 384/144
public/offline refusal products remain intact.

For every CHUNKED cell, the collector compares the actual mrk3 whole-column
tape to the ordered mrk4 shards. Five distinct Object sites (root, docs,
tagged.doc, pair.left, pair.right) retain full structure statistics and actual
split chunk records. Each site has a real multiple-chunk mark. The 160 reported
site/mark entries contain 736 one-row chunk records; paired mark-format reports
share the same mrk4 schedule witness and are not independent observations.
Outer Array sizes are decoded from the named persisted UInt64 callbacks and
checked against separate literal per-parent vectors, including empty and
unequal children. Root's three isolated report-contract seeds reject a
same-total reordered size vector, merged chunk records and a reordered Object
callback roster. These are auditor sensitivity checks, not production-reader
corruption tests.

The old runtime directory disappeared before this fresh capture. The official
immutable artifact was recovered to
`/private/tmp/crystal-click-w263-runtime-recovery.B9uAPX`; carrier, expanded and
stripped sizes/hashes match the existing pin exactly. No version substitution,
source/runtime equivalence or latest-upstream claim is made. The qualified
baseline and recovery identities are indexed in
[native baseline evidence](../.landmark/evidence/compact-json-w263-native-baseline.json).

Native baseline evidence:
`/private/tmp/crystal-click-w263-baseline-six-layouts.bniER3/summary.json`.
The guarded native probe and helper both exited 0. Root independently checked
48 unique labels, 192 real granules and exactly six observed persisted triples
`[wire_version, shared_version, buckets]`: `[0,0,1]`, `[2,0,1]`, `[4,0,1]`,
`[4,1,2]`, `[4,2,2]`, `[4,3,2]`, each in 32 granules. Both facades read the
UInt64 control correctly in every cell. The exact JSON column/API product
produced 384 expected reader refusals; recursive offline wrappers produced
144 expected refusals. This establishes missing behavior, not JSON read
compatibility or actual multi-chunk coverage at every selected child site.
The helper SHA256 is
`344beb7b25abad3f85bad436549bfe8de4c7a38b3a03337d4ad007b006e07f93`.

Instrument refutations before that qualifying run: the initial native JSON
literal oracle expected UInt64 for inferred small positive integers, while
native observation and `JSONExtractTree.cpp:2390-2428,2488-2520` establish
Int64 for this fixture. A later 48-label capture physically covered only four
layouts because prefix matching collapsed MAP_WITH_BUCKETS and
ADVANCED_CHUNKED into shorter names. Exact-label selection, an independent
literal six-layout oracle and seeded collision checks replace that instrument.
Neither earlier capture qualifies the complete six-layout target.

Separate bounded coordinate discriminator:
`/private/tmp/crystal-click-w263-coordinate-final.xxoHaq/summary.json`.
Two native root-JSON mrk4 parts (ADVANCED and CHUNKED) produced 36 saved pairs
that resolve inside their original whole-file intervals, including empty
data/copy roles. The CHUNKED witness contains bucket chunk counts `[1,1]`.
This is a source-coordinate anchor only, not the 48-cell read qualification.

Instrument preflight (not native RED or layout qualification): two bounded
invocations of the pinned CH executable on 2026-10-11 accepted canonical
JSON/Array(JSON) declarations and exposed the nine named Object/Dynamic/String,
bucket/chunk/Variant/propagation settings. They did not create, CHECK or inspect
the 48-cell part matrix. Before baseline execution the fixture was corrected
to have three inferred paths competing for two Dynamic paths, and the helper
was corrected to scan EOF before any nonempty window. Persisted shared-path
spill, Dynamic SharedVariant and actual layout/chunk witnesses remain required;
requested settings alone do not satisfy them.
