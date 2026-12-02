# Caller-run materialized-view transform frontier

## Parent row offsets in ordered projections (W302)

The target declaration `PROJECTION p (SELECT k, _part_offset ORDER BY k)`
uses a plain UInt64 target column as the ascending key. The callback supplies
a regular Wide or Compact projection with the physical columns `k` and
`_parent_part_offset UInt64`. The offset is the zero-based position in the
published parent part after the transform. The projection key may be the
parent's primary key or a plain UInt64 value column. Each child row must
refer to a parent row with the same key, and the offsets must cover the
parent exactly once. Rows with equal projection keys may appear in any
order. Parent and child keep independent mark grids.

The binder checks the physical offset column and uses each column's own
row grid before the writers stage any files. It reads scalars from the
detached key and column owners and uses one bit per row to detect
duplicates. A physical column named `_part_offset` follows the ordinary
projection path.
The virtual path reserves `_parent_part_offset` and `_part_index` in the
target schema. Revert the feature commit to roll back this admission.

Run `crystal spec spec/offline_materialized_view_offset_projection_w302_spec.cr`
to check both key sources, cross-mark readback and misbound offsets. Native
qualification compares the stock and Crystal key-offset pairs and verifies
selective queries in two modes. A covering query forces the projection to
serve both columns. A query for a parent-only payload uses projection index
filtering during the parent read. Compare its ordered RowBinary with both
projection-disabled execution and a join on the physical offset lane.

### W302 qualification

Debug and Release each passed 45 examples across the transform and
projection suites. The offset tests reject a same-key duplicate, an
out-of-range offset, a permutation that pairs different keys, and an
overlong final granule before publication. They also exercise different
parent and child mark grids and a stored `_part_offset` column.

ClickHouse 26.11.1.2919 (`54516`) passed `ATTACH PART` and `CHECK TABLE`
for Wide/Wide, Wide/Compact, Compact/Wide and Compact/Compact parent/child
pairs. The seven-row case used four data granules plus a terminal mark
per part, with plain marks and indexes and MRK4 for each Compact part.
The fixture has repeated projection keys and String payloads containing
empty, UTF-8 and NUL values. Each attached child matched the stock child
and literal key-offset pairs. Crystal reopened both for a five-row window
across three marks.

The ClickHouse binary SHA-256 was
`f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514`.

For `value = 2`, the covering query returned offsets 1 and 4 and used
two of four child granules. The parent-only `id, label` query showed
`by_value` applied during reading in `EXPLAIN projections=1`, with two
projection marks. Its ordered 20-byte RowBinary output matched the
projection-disabled query, an explicit join on the physical offsets,
and the literal rows in every pair. The output SHA-256 was
`3209f0c4fb34dca19a4eb16a53bca79475d8dc74040af983cce441a7e0ca840b`.

The offline target DDL copy omitted the native `compress_marks`,
`compress_primary_key` and `write_marks_for_substreams_in_compact_parts`
table settings. The ClickHouse targets kept those settings throughout.
Refresh this comparison after changing projection metadata, child mark
layout, or offset-to-parent row semantics.

## Ordered UInt64 group keys in aggregate projections (W298)

The projection declaration and callback bind an ordered list of distinct,
plain UInt64 group keys. SELECT may omit or reorder these keys. The
physical child starts with the keys in GROUP BY order and has one to four
of the existing Count, Sum, Min and Max state columns in SELECT aggregate
order. The grouped rows must be strictly increasing lexicographically.
Every key lane has the same row count and remains paired with its state
through staging and readback.

The Wide child constructors accept `compress_marks: true` for the
[compressed mark profile](PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-marks-w299).
Both child layouts accept `compress_primary_key: true` for the
[Wide](PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-indexes-w300)
and [Compact](PROJECTION_PUBLICATION_FRONTIER.md#compressed-compact-aggregate-projection-indexes-w301)
compressed index profiles. The callback uses the same key and state
inputs with these options.

Both parent layouts can publish either a Wide child or a Compact MRK4
child. The primary index contains a little-endian UInt64 for each key in
each mark-start tuple, followed by the final row's tuple. `primary.idx`
is the default in both layouts.
The array overload snapshots the key names and UInt64 cells up to a
64 MiB logical payload bound. For three or more keys, Wide publication
charges the detached arrays and value carriers to the shared write budget
before expanding the key lanes. Compact construction caps the additional
key carriers at 64 MiB of logical workspace. The column caps include the
states and are 4,096 for Wide and 16 for Compact publication. The mark
and index limits also apply. Other key types, additional state families,
and MRK3 marks on Compact aggregate children remain open.

Compact typed state scans check the index shape, hidden key spans and
fixed-width state spans. Wide Count scans and mixed-layout state scans
also preflight the relevant key roster and mark axes. Crystal's typed
scan takes a row window. The staged writer verifies every index cell
against the key data. The native witness checks the attached bytes and
ClickHouse's granule selection.

The failure mode is an attachable child that loses or misattributes a
group when a later key is used for pruning. Read a stock three-key child,
then compare mark-start and terminal tuples and state bytes against stock
for both child layouts under both parent layouts. Compare forced and
projection-disabled grouping and check selection by a prefix extended with
a later key. Test repeated prefixes, duplicate tuples, out-of-order keys,
different hidden key rosters and invalid later-mark spans before callbacks.
Run the affected Crystal specs and native comparison in Debug and Release.
Revert the feature commit to roll it back.

### Qualification

Debug and Release each passed 304 examples across 44 affected spec files
and a separate read of a stock Compact child with three group keys.

ClickHouse 26.10.1.1201 attached and checked each Wide/Compact parent
and child pairing with four group keys. Each pair matched the stock
mark-start and terminal index tuples, aggregate state bytes, and grouped
results. Crystal reopened both the stock and attached children for full
and cross-mark scans. In the tested Wide child of a Wide parent, extending
a three-key prefix with the fourth key reduced selection from two of
seven granules to one.

The Wide children used plain MRK2 marks. The Compact children exercised
plain and compressed MRK4 marks. The Compact-parent/Wide-child stock
control used plain marks so Crystal could reopen the Wide aggregate
transport. The attachment used a compressed Compact parent and a plain
Wide child. The Crystal catalog consumed a copy of the target DDL with
`compress_marks`, `compress_primary_key` and
`replace_long_file_name_to_hash` removed from table settings. The native
target kept those settings through ATTACH and query execution. See the
[W298 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w298.json).

## Two UInt64 group keys in a Compact aggregate projection (W297)

Extend the Compact MRK4 aggregate child to two distinct plain UInt64
`GROUP BY` columns under either parent layout. The callback supplies two
detached, aligned key columns through `CompactPartProjection.precomputed_aggregate`.
Key pairs must ascend lexicographically. Repeated leading keys and a reset
of the second key when the first increases are valid. The child stores the
keys in GROUP BY order and the existing Count, Sum, Min and Max states in
SELECT aggregate order. The uncompressed `primary.idx` stores one 16-byte
pair per mark start and the terminal pair from the final row.

The writer checks staged keys and index against the callback's key columns.
Typed aggregate scans preflight both key callbacks and their byte spans over
the whole part, including state-only windows, and check matching ordered key
rosters in mixed Wide and Compact children. Reject unsupported key types and
counts, duplicate or descending pairs, and a key or aggregate roster that
differs from the target DDL. The ordinary Compact index reader serves scalar
keys.

The critical failure is a child that attaches but prunes a valid group when
both keys are constrained. Read a stock Compact child and compare its exact
state bytes and mark-start and terminal index pairs with Crystal output.
In Debug and Release, attach and check both parent layouts in ClickHouse,
compare forced and projection-disabled results, and measure granules with
one and two key predicates. Reopen both attachments in Crystal. Exercise
a malformed hidden second-key span beyond a one-row window and regress
single-key and mixed-layout scans. Revert the feature commit to roll back.

### Qualification

Debug and Release each passed 296 examples across 43 affected spec files and
a separate typed scan of a stock Compact aggregate child.

In each build mode, ClickHouse 26.10.1.1201 attached and checked both parent
layouts with Compact children. The child under the Wide parent used plain
MRK4 marks and the child under the Compact parent used compressed marks. Both
orders of the group keys matched the compound primary index and state bytes
of their stock controls. Forced and projection-disabled queries returned the
same groups. In each child, the leading-key predicate selected two of five
granules. The two-key predicate selected one for a group inside a granule
and two for a group at its boundary. Crystal reopened each
attachment for full and cross-mark scans. See the
[native witness runner](../scripts/verify_materialized_view_aggregate_projection_w297.rb)
and [W297 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w297.json).

## Compact UInt64 aggregate projection publication from a transform (W296)

The Compact MRK4 child accepts one plain UInt64 `GROUP BY` key and
one state per group for each selected aggregate. The query can use any
combination of `sum(value)`, `min(value)`, `max(value)`, and `count()`.
Each non-Count argument is a plain UInt64 target column. The physical
schema starts with the key and keeps the canonical aggregate columns
in SELECT order, with at most one of each function. Both parent layouts
use the same Compact child writer with plain or compressed MRK4 marks
and an uncompressed primary index.

The callback supplies sorted, distinct keys and the matching states through
`CompactPartProjection.precomputed_aggregate`. It may supply a single
aggregate or combine them. The writer checks group cardinality against the
parent rows and Count conservation when Count is present. Sum uses eight
little-endian bytes, including zero and wraparound. Min and Max use a
presence byte of `01` and eight little-endian bytes. A grouped UInt64
extremum is present for each written group. Count uses the existing
VarUInt state codec.

The reader admits the canonical projection roster and checks single
callbacks and exact fixed-width spans over every data mark before yielding
rows, including aggregate-only windows. It uses the existing BinaryBulk
accessor for Sum, Min and Max and the Count accessor for Count. Ordinary
Compact aggregate columns, compound group keys, additional functions,
MRK3 and compressed primary indexes remain outside the profile.

The principal failure is a child that attaches but assigns a state to the
wrong group or yields a wrong aggregate in a forced projection query. A
stock Compact child with a wrapped Sum and UInt64 extrema exercises the
prior read refusal. Focused specs must cover DDL and state-roster binding,
invalid extents or extrema, and short and cross-mark scans. Both build
modes must read stock children and publish children that ClickHouse attaches
and checks under Wide and Compact parents. Compare native forced and
projection-disabled results and exact state and index bytes, and reopen
the attachments in Crystal. Revert the feature commit to roll back.

### Qualification

Debug and Release each passed 288 examples across 42 affected spec files
and a separate typed scan of stock Compact aggregate children.

In both Crystal build modes, ClickHouse 26.10.1.1201 attached and checked
a Wide parent with a `data.mrk4` child and a Compact parent with a
`data.cmrk4` child. Both children contained `sum(value)`, `min(value)`, and
`max(value)`. The Wide parent case also included `count()` between the
extrema in SELECT order.
The state bytes and four primary-index entries matched stock ClickHouse
for both children, and Crystal reopened the attachments for full and
cross-mark reads. Forced `by_group` queries matched projection-disabled
results. With `group_key = 42`, ClickHouse selected one of three child
granules in both cases. See the
[native witness runner](../scripts/verify_materialized_view_aggregate_projection_w296.rb)
and [W296 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w296.json).

## Compact Count projection publication from a transform (W295)

This profile admits a Compact MRK4 child with an uncompressed `primary.idx`
for one plain UInt64 `GROUP BY` key and `count()` under either parent layout.
The callback supplies strictly ascending group keys and positive counts
through `CompactPartProjection.precomputed_count`. The child's exact physical
columns are the key and `count()` of type `AggregateFunction(count)`.
The shared Compact writer encodes the Count state through BinaryBulk and
checks it on readback. Publication requires the counts to sum to the
parent's rows and uses the existing parent staging and checksum summary.

The typed projection scan uses the existing Count batch accessor and
checks the key's callback name and exact UInt64 span in every data mark
even when the selection omits the key. Mixed Wide and Compact Count
scans require the same ordered group key names in every selected child.
Compact MRK3, compressed primary indexes, more group keys, additional
aggregate states, and ordinary Compact Count inputs remain outside this
profile.

The compatibility failure to catch is a child that attaches yet returns
incorrect grouped counts. The baseline scans a stock Compact Count child
through the existing selection entry point. The new checks require exact
state and primary-index comparisons with stock ClickHouse, full and
filtered forced-projection queries against projection-disabled controls,
and full and cross-mark Crystal scans of both attached parent layouts.
They also exercise a rejected count total, a shortened key interval in a
later mark, and a mismatched hidden key across children before a callback
can consume rows. Revert the feature commit to roll back this profile.

### Qualification

Debug and Release each passed 281 examples across 41 spec files and a
separate typed scan of a stock Compact Count child. The specs also
exercise a Count-only window that spans Wide and Compact children.

ClickHouse 26.10.1.1201 attached and checked a Wide parent with a
`data.mrk4` child and a Compact parent with a `data.cmrk4` child in both
build modes. The state reads and primary indexes matched the stock
controls, including the terminal index entry. Forced `by_group` queries
matched queries with projections disabled. Filtering by `group_key = 42`
read one of three child granules. Crystal reopened both attachments and
scanned the children in full and across marks. See the
[native witness runner](../scripts/verify_materialized_view_aggregate_projection_w295.rb)
and [W295 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w295.json).

## Two UInt64 group keys in an aggregate projection (W294)

This profile extends `8bc4a36` to two distinct plain UInt64 `GROUP BY`
columns. A Wide aggregate child under either parent layout stores the keys
in GROUP BY order, even when SELECT omits or reorders them. It then stores
the canonical `count()`, `sum(value)`, `min(value)`, and `max(value)` state
columns in SELECT aggregate order, with at most one of each function.
The callback supplies both aligned key columns with strictly ascending
lexicographic pairs and one state per pair for each aggregate. Equal
first keys and resets in the second key are valid. The Count total
continues to cover the parent.

The child writes uncompressed `primary.idx` entries as two consecutive
little-endian UInt64 values for each data mark's first row and the final
row. Before publication, the writer checks the staged keys and index
against the callback's key columns. A manifest-bound typed Count read
checks the physical declarations, file sizes, and mark grids of both key
columns even when the selection omits them. The existing single-key path
serves ordinary parts and single-key projections.

Reject duplicate, computed, non-UInt64, or additional keys, mismatched
key order, and duplicate or descending key pairs. This profile covers the
existing single-key parents and Wide aggregate children.

The decisive failure is a part that attaches but answers a compound-key
range incorrectly. The baseline rejects the second key before invoking
caller code. Compare the literal primary-index entries with stock
ClickHouse, including the terminal pair and a reset in the second key.
Require forced `by_group` plans for both parent layouts. Compare full and
key-filtered groups with projection-disabled queries, and the granules
selected by both predicates with those selected by the leading key alone.
Reopen both attachments and scan through a child mark boundary. Run
focused and single-key regression specs in Debug and Release. Revert the
feature commit to roll back this profile.

### Qualification

Debug and Release each passed 187 examples across 27 spec files. The
Crystal specs cover invalid key rosters, mismatched Count totals,
caller-owned key snapshots, and a truncated unselected second key.

On ClickHouse 26.10.1.1201, both Crystal build modes produced a Compact
MRK4 parent with a Wide MRK2 child containing all four aggregate states,
and a Wide MRK2 parent with a Wide MRK2 Count-only child. The two cases
use opposite group-key orders. ClickHouse attached and checked both
pairs. The five entries of each compound index, including the final row
pair, matched the index of a stock projection byte for byte.

The forced plans read `by_group`, and full and filtered results matched
the parent queries with projection optimization disabled. A leading-key
predicate read two of four child granules. Adding the second key
predicate reduced the read to one of four in both cases. Crystal
reopened both attachments and scanned the parent and child in full and
across marks, including selection of `count()` alone. See the
[native witness runner](../scripts/verify_materialized_view_aggregate_projection_w294.rb)
and [W294 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w294.json).

## UInt64 Min and Max projection publication from a transform (W293)

This profile extends `75ca1c9`. One plain UInt64 `GROUP BY` key admits
`min(value)` and `max(value)` over plain UInt64 target columns. A
projection can use either state on its own or combine them with the
existing `count()` and `sum(value)` states, with at most one of each
function. The physical schema starts with the group key, followed by the
canonical aggregate column names in SELECT order. SQL aliases must be
unique and must not shadow the key or an aggregate argument.

- The callback supplies sorted distinct group keys and one state per
  key and selected aggregate through
  `WidePartProjection.precomputed_aggregate`. The new state constructors
  are `WidePartProjectionAggregate.min_uint64` and `.max_uint64`.
  A present UInt64 extremum uses one byte of value presence followed by
  eight little-endian bytes. The existing aggregate codec owns the state
  grammar. Each function can use a different UInt64 column. The callback
  computes the states from the transformed rows.
- The existing writer stages the Wide child under a Wide or Compact
  parent and validates the exact schema and mark grid before publication.
  Count state values must be positive and sum to the parent row count
  whenever Count is present. A mixed Count projection uses the
  manifest-bound typed projection reader and validates the UInt64 key
  even when it is absent from the selection.
- Reject computed or non-UInt64 arguments, repeated aggregate functions,
  multiple group keys, incompatible aliases, and mismatched state owners.
  Compact aggregate children and automatic aggregation of transformed
  rows are outside this profile.

The failure to catch is a part that passes ATTACH and CHECK but returns
different extrema when the query chooses the projection. Reproduce the
old DDL refusal before the callback. Run the focused, publication, and
state codec regressions in Debug and Release. With pinned ClickHouse,
compare the literal state bytes and grouped results against the parent
and require a forced plan that names the projection for both parent
layouts. Reopen both attachments and scan through a child mark boundary.
Revert the feature commit to roll back the API.

### Qualification

Debug and Release each passed 168 examples across 25 spec files. The
Crystal specs cover each extremum on its own, mixed aggregate order,
invalid bindings, the Count total, and exact state bytes across marks.

ClickHouse 26.10.1.1201 attached and checked a Compact MRK4 parent with a
Wide MRK2 `min, max` child, and a Wide MRK2 parent with a Wide MRK2
`max, count, min, sum` child. Both forced plans read `by_group`, and the
results matched grouping the same nine rows with projection optimization
disabled. The three groups had counts `[3, 4, 2]`. The exact RowBinary
checks include zero, `UInt64::MAX`, an asymmetric value and wrapped Sum.
Crystal reopened byte-identical copies of both attachments and read the
parent and child columns in full and across marks. See the
[native witness runner](../scripts/verify_materialized_view_aggregate_projection_w293.rb)
and [W293 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w293.json).

## UInt64 Sum projection publication from a transform (W292)

This profile extends `45b55f2`. The target can declare one plain UInt64
`GROUP BY` key with `sum(value)` over one plain UInt64 target column,
optionally alongside `count()`. The key may appear anywhere in the SELECT
list or be omitted. The physical schema starts with the key and uses the
exact ClickHouse mergeable-state column names and order. The UInt64 Sum
state is eight little-endian bytes, with zero and wraparound valid.

- The callback provides the ordered aggregate state columns and sorted
  distinct keys for the transformed rows. Each state column has one value
  per key, and the number of groups cannot exceed the parent row count.
  The caller owns the correspondence between the states and the parent rows.
  The existing Count total check applies whenever the child contains a
  Count state.
- A Wide aggregate child can be published under a Wide or Compact parent
  through the existing projection staging, readback, and checksums. The
  catalog matches the exact state roster and order to the target DDL after
  the source scan and target identity revalidation.
- Reject additional aggregate calls, Count arguments, non-UInt64 Sum
  arguments, computed arguments and keys, and mismatched state owners.
  Keep the existing Count-only and plain projection paths admitted.

The highest-risk failure is a part that attaches successfully but returns
the wrong group totals. First reproduce the pre-callback refusal on the
baseline. Check accepted DDL and mismatched state rosters, the Count total
guard, and full and cross-mark state reads in Debug and Release. Check
stock ClickHouse schemas, ATTACH, CHECK, exact serialized states and
grouped results for both parent layouts. The forced plans must name the
projection. Revert the feature commit to roll back the API.

### Qualification

Debug and Release each passed 132 examples across 20 spec files. The
Crystal specs cover Sum alone, both Sum and Count orders, exact state
bytes, mismatched DDL, and full and cross-mark reads.

On ClickHouse 26.10.1.1201, both modes transformed a five-row stock source
into a Compact MRK4 parent with a Sum-first Wide MRK2 child and a Wide MRK2
parent with a Count-first Wide MRK2 child. Both pairs passed `ATTACH PART`
and `CHECK TABLE`. Each three-row child has data granules `[2, 1]`.
Its RowBinary states match the expected bytes, including
`UInt64::MAX + 1` wrapping to zero. The forced plans selected `by_group`
and returned the same results as grouping the parent rows. The offline
catalog reopened byte-identical copies of the attached parts and read both
parents and children in full and across a mark boundary.
See the [W292 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w292.json)
and [native witness runner](../scripts/verify_materialized_view_aggregate_projection_w292.rb).

## Count projection publication from a transform (W291)

This profile extends `73ef49a`. A target can declare
`PROJECTION p (SELECT group_key, count() GROUP BY group_key)` over one plain
UInt64 column. The SELECT may omit the group key, list it before or after
the aggregate, and give `count()` an `AS` alias with a plain ASCII identifier.
The physical roster always starts with the key and names the state column
`count()`. The group key can differ from the parent's key.

- The callback groups the rows it supplies to the parent, sorts the distinct
  group keys in ascending order, and returns the key and count arrays through
  `WidePartProjection.precomputed_count`. The count values are positive and
  their sum must equal the transformed parent row count. The caller owns the
  correspondence between the group keys, their counts, and the parent values.
- The catalog checks the supported DDL before invoking the callback and binds
  the exact ordered `(group_key UInt64, count() AggregateFunction(count))`
  schema after completing the scan and revalidating the target. Aggregate
  children have one row per group and their own marks. A Wide count child can
  accompany a Wide or Compact parent and can coexist with plain projections.
  The existing writer budgets, staged readback, and checksum summary cover the
  child before the parent is published in one directory rename.
- The parser rejects other aggregate functions, `count` with arguments, and
  computed or multiple group keys before the callback. Publication requires
  matching child kinds and names, sorted unique group keys, and a valid count
  total.

This slice changes persistent part output. Revert the feature commit to roll
back the API. The strongest failure is a valid-looking part that returns wrong
results when ClickHouse chooses the child. The baseline rejects the stock
DDL before the callback. Debug and Release specs must exercise the exact DDL
binding, distinct key and count invariants, and failure without a published
part. Against pinned ClickHouse, verify ATTACH, CHECK, literal parent rows and
serialized count states, direct and forced grouped results, and the named
projection in the forced plan. Reopen both parent layouts and scan the child
on its own mark grid through the offline catalog.

### Qualification

Debug and Release each passed 115 examples across 15 spec files. On
ClickHouse 26.10.1.1201, both modes transformed a stock Wide source into a
six-row Compact MRK4 parent and a 131-row Wide MRK2 parent. Each part has a
three-row Wide child with data granules `[2, 1]`. Both passed `ATTACH PART`
and `CHECK TABLE`. The exact parent and child RowBinary checks include a
count of 128 encoded as VarUInt `80 01`. The forced grouped plans selected
`by_group` and returned the same counts as grouping the parent rows.
`OfflineCatalog` reopened byte-identical copies of the attached parts and
read full rows and the window `[1, 3)`, which crosses a child mark boundary.
See the [W291 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w291.json)
and [native witness runner](../scripts/verify_materialized_view_aggregate_projection_w291.rb).

## Projection publication from a transform (W290)

This profile extends `80c890d`.

- Both transform output owners can carry an ordered roster of caller-computed
  `WidePartProjection` and `CompactPartProjection` children. The existing part
  writers own preparation, staged readback, aggregate budgets, checksum
  summaries, and atomic publication.
- Target DDL admission derives the expected names and exact ordered schemas
  from simple `SELECT key, column, ... ORDER BY key` projections over plain
  target columns. The first selected column is the ascending UInt64 key and
  can differ from the parent key. Match children by name and pass them to the
  writer in callback order. Each declaration has one child with the parent's
  row count and an independent granule grid. The callback supplies its rows
  in child key order.
  Expressions, aliases, and general sorting keys remain outside the plain
  projection profile.
- Reject unsupported declarations before the callback. After a complete scan
  and metadata revalidation, reject missing, extra, duplicate, or mismatched
  child outputs. Match prepared child types and column order at the existing
  writer boundary. A late child failure must remove the entire staged part.
- Revert the single feature commit to roll back. Verify the missing capability
  against the baseline, then run the focused transform and writer regressions
  in Debug and Release. Against pinned ClickHouse, transform stock source
  rows into both mixed pairs. Require ATTACH, CHECK, exact parent and
  projection rows, forced projection selection, and offline reopen.

### Qualification

Debug and Release each passed 95 examples across 12 spec files. The
focused cases check exact DDL binding, callback-time DDL changes, and
cleanup when staged child readback exceeds the shared budget.

On ClickHouse 26.10.1.1201, both modes turned eight stock source rows into
six transformed rows per part. The Compact parent with a Wide child and
the Wide parent with a Compact child each passed ATTACH and CHECK. Both
used parent granules of two rows and projection granules of three rows.
Direct parent, direct projection, and forced projection queries matched
literal RowBinary. The forced plan selected `by_score`. `OfflineCatalog`
reopened copies of both attached parts and returned exact full rows and
the projection window `[2, 4)` with parent part identity.
See the [W290 evidence](../.landmark/evidence/materialized-view-projection-transform-w290.json)
and [native witness runner](../scripts/verify_materialized_view_projection_transform_w290.rb).

## Compact target publication (W286)

One callback over one catalog-resolved part
can request Compact publication by supplying `mark_format:` to
`OfflineCatalog#transform_materialized_view_part` and returning a detached
`CompactPartTransformOutput`. The existing Wide call retains its signature
and behavior. Both layouts use the same one-shot scan, identity revalidation,
destination checks, and exact ordered target schema contract. Compact output
uses existing Compact column owners, mark/profile options, codec and transport
limits, and staged readback. Match the writer's canonical key/value roster to
the persisted target before data-stream encoding and directory staging.

The target remains an unpartitioned ordinary MergeTree with one ascending
UInt64 key, plain columns, and matching index granularity. The Compact route
admits the existing known settings shape with nonnegative paired Wide format
thresholds. Thresholds govern ordinary insert format selection. The requested
mark format determines the detached output. Unknown settings, including an
explicit fixed-granularity override, are refused along with unresolved identities
and schema mismatches. A declaration-only preflight checks the target's
Compact owner before the callback. The writer checks the supplied value
owners, context rosters, and layout under its existing physical limits.

### Qualification

The baseline `08f5f50` rejects `mark_format:` at compile time. The prior
Wide call passes its control, including a nonlocal exit after a full scan.
DEBUG and RELEASE each pass 86 examples across 17 spec files. The new path
covers Wide and Compact sources, both mark formats,
compressed MRK4, and exact output values after filtering and rekeying.
Incomplete scans, nonlocal exits, schema drift, mismatched output rosters,
and occupied destinations leave no new detached part.

In both Crystal build modes, ClickHouse 26.10.1.1201 accepts four generated
parts across plain MRK3/MRK4 and String S0/S1. Each callback takes six rows
from a stock Wide part and produces four rows in two data granules. The
schema includes root Dynamic, root JSON, and `Array(Tuple(JSON, Dynamic))`.
ATTACH, CHECK, and reopening preserve exact values and generated file bytes.
The stock control also attaches a Compact part beside a preexisting Wide
part. The hostile review checks the ordered schema refusal after a full
callback, the no-publication contract, and a byte change in a copied part.
See the [qualification evidence](../.landmark/evidence/materialized-view-compact-transform-w286.json).

Revert the atomic slice for rollback. Persisted SQL execution, projections,
general keys and partitions, and performance remain outside this slice.

## Wide target publication (W257)

Document status: admitted W257; VERIFIED / root adversary ROBUST within the
bounded caller-run transform target (2026-10-10).
Current frontier: one catalog-bound source part, one complete Crystal callback
scan, and exact target-DDL-bound detached Wide publication through existing owners.
Baseline: `84ba802c503f7d9be8fc75e9a7d07cbf8ecfa99c` (W256).
Bounded context: offline Atomic catalog, one resolved source part, a Crystal
callback, and exclusive detached publication into the resolved MV target.

## Purpose and claim boundary

The existing W88 materializer admits only an exact two-column identity SELECT.
The new operation reads a catalog-bound source part and lets caller code filter,
compute, and rekey rows. It binds the returned writer owners to the persisted
target schema before publication. It does not interpret the MV SELECT, prove
callback provenance, fire an MV, attach a part, or establish target freshness.
An identity read/write or precomputed-row publication alone is not its DoD.

## Admitted surface

- `OfflineCatalog#transform_materialized_view_part(database, view_name,
  source_part_name, source_columns, output_part_name, ...)` passes an
  `OfflinePartTransformInput` to one callback, expects a
  `WidePartTransformOutput`, and returns the canonical detached part path.
- Source inventory must be complete with exactly one direct source reference.
  Unqualified references use the declaring database. Target resolution reuses
  the existing UUID-aware named/inner target resolver.
- The selected source must belong to the globally resolved candidate set. Its
  selected columns use existing typed DDL/part preflight, not a raw-path bypass.
  A shared typed-selection admission owner must distinguish exact Object roots,
  canonical JSON-free DynamicBulk declarations, recursive Tuple/Array roots
  containing JSON, existing typed/static routes, and virtual JSON typed paths.
  It reuses the existing bounded declaration parsers and physical readers;
  it does not admit arbitrary type/layout products. Both typed-DDL checks use
  the same selection-aware owner, while virtual paths retain their existing
  leaf-type gate and literal-dotted-name ambiguity refusal.
  The new candidate-scoped transform seam rejects selected ALIAS columns (or
  an ALIAS parent of a selected virtual path) before the outer callback. This
  does not change alias policy for unrelated existing scan APIs.
- Target: persisted ordinary MergeTree, no column modifiers, no projections,
  unpartitioned, first column is its single ascending UInt64 key. Target SETTINGS
  admit only matching `index_granularity` and the paired Wide thresholds
  `min_rows_for_wide_part=0,min_bytes_for_wide_part=0`, without duplicates.
  Both Wide thresholds may be omitted; if one is explicit, both must be zero.
  Omitted granularity means 8192. The target's default insert-format policy does
  not prohibit attaching a compatible Wide part. Unknown layout clauses/settings
  are rejected.
  Explicit writer serialization profiles are validated through existing owners
  and the native witness; target SETTINGS are not a generic compatibility proxy.
- The callback may scan once, to completion. Reentry, a second scan, no scan,
  early exit, and use after the outer callback returns are rejected. Escaped
  handles are invalidated on both success and failure.
- Normal scans carry exact batch `row_count`; the handle counts delivered rows
  and requires normal full-scan return, not just delivery of the last batch.
  Old manually assembled batch constructors remain source-compatible with an
  optional unknown count (`nil`), never a fabricated zero.
- Output uses the existing `WidePartColumn.binary_bulk`, `.dynamic_bulk`,
  `.object`, and `.recursive` owners. Names, ordered roster, and exact canonical
  declarations must match the target. There is no new universal serde layer or
  alias normalization. Equivalent noncanonical spellings can be rejected.
- One writer operation prepares each owner once under its existing shared
  budgets. `WidePartSchemaBinding` validates prepared names/declarations before
  metadata, encoding, staging, or publication. Existing unbound callers retain
  their behavior through an optional final binding argument.
- Destination is derived only from the resolved target's plain existing
  `detached` directory and a canonical unpartitioned `all_*` basename. Existing
  target candidate overlap and occupied destinations are rejected.
- Before publication, re-resolve metadata/UUIDs and the source candidate, then
  recheck destination/target identity. This detects changes to the compared DDL,
  UUID, path, candidate identity/count, and layout fields. It does not certify
  source-stream immutability or detect every same-identity payload rewrite;
  it is not a filesystem transaction against concurrent adversaries.

## Rejected and non-guaranteed surface

SQL expressions, joins, functions, automatic refresh/backfill, server triggers,
exact dependency graphs, source/target aliases, target projections, computed or
modified target columns, arbitrary destinations, partitioned targets, general
sorting keys, empty output parts, and concurrent server/catalog mutation remain
rejected or outside this slice. Caller output must already be nondecreasing by
the target key. Block-number identity is not a key-value range.

Late source corruption can occur after earlier callback batches. No part is
published unless the whole scan and callback succeed; arbitrary external side
effects in caller code cannot be rolled back. Writer budgets do not bound caller
accumulation before owner preparation. Exclusive ownership of the catalog and
destination hierarchy is required. Process death after atomic publication can
leave a complete detached artifact requiring reconciliation.

## Execution order

1. Validate arguments, view inventory, resolved source/target identities, target
   layout, and destination; open the selected typed source reader.
2. Invoke the callback with a one-shot handle; require full scan completion;
   invalidate the handle in `ensure`.
3. Refresh catalog identities and layout/destination checks.
4. Prepare output owners once, apply target schema binding, then use the existing
   staged readback and exclusive atomic publisher.

## Falsifiers and DoD

- Behavioral RED on the baseline: healthy W88 identity control, then rejection
  of a valid non-identity filtered view. This does not authorize widening W88 SQL.
- Positive callback fixture filters several source rows, changes keys and
  payloads, retains ragged/empty recursive children, and constructs all four
  owner families. An identity copy must fail its independent value oracle.
- Invalid target UUID, alias, layout, projection/modifier, or source physical
  schema: zero outer callback calls and no destination.
- Callback exception (including after a batch), missing/incomplete scan,
  reentry, second scan, output roster mismatch, and callback
  metadata mutation: refusal with no published destination/stage residue.
- A retained handle rejects post-callback use even after a successful
  publication; retaining a reference is not itself observable misuse and does
  not retroactively roll back a completed detached publication.
- DEBUG and RELEASE focused specs: W257 plus W88, W228, W245, W256 guards.
- Bounded pinned stock ClickHouse witness: source rows inserted before the MV
  exists, empty target, library callback transforms, then native ATTACH/CHECK and
  exact independently constructed RowBinary output comparison. Native thread
  count 1, 512 MiB memory, 10 s timeout plus 2 s kill grace.

Root executes heavy commands serially through `run_safe.sh` with Crystal
`--single-module --threads 1 --link-flags=-fuse-ld=ld --error-trace`, 600 s timeout,
12 GiB ceiling, and 50% free-memory guard. Release adds `--release`.
Expected signals are observed behavioral RED followed by green bounded specs,
native checksum validation, exact transformed rows, and negative publication
controls. Source state/tool pins must be recorded with the evidence.
Recorded gate-packaging history: the combined 29-file RELEASE attempt was terminated by the process-tree memory
guard (12 GiB) before any test result. It is operationally inconclusive, not a
behavioral failure or success. The first fallback plan split the identical
ordered roster into two nonoverlapping serial cohorts (first 14 files, then
the remaining 15), with the same compiler flags and unchanged guard. This
changed only gate packaging, not admission, production code, coverage roster,
or the resource ceiling.
The first 14-file cohort also hit the same memory guard before tests
(`12585056KB > 12288MB` after approximately 269 seconds). This is a second
operationally inconclusive compilation attempt, not a RELEASE test result.
The following packaging probe isolated the two W257 specs, then partitioned
the remaining ordered 27 files into nonoverlapping groups of at most five.
The 29-file coverage roster, source seal, flags and resource guards stayed fixed.

## Implementation plan and ownership

Risk: CAUTION (public callback API and persistent detached publication).
Rollback: clean baseline plus one atomic local feature commit; no remote push.
Strongest failure: a valid part published against the wrong catalog target or
after an incomplete source scan. Guards above are load-bearing.

1. Offline owner: `offline_part_transform_input.cr`,
   `offline_materialized_view_part_transform.cr`, candidate-scoped seam in
   `offline_table.cr`, small facade/layout seam in `offline_catalog.cr`,
   exact scan counts in `wide_part_table.cr` and
   `wide_part_table/wide_part_table_batch.cr`,
   shared typed-selection admission in its own class/file,
   `spec/offline_materialized_view_transform_w257_spec.cr`.
2. Writer owner: `wide_part_transform_output.cr`,
   `wide_part_writer/wide_part_schema_binding.cr`, optional final binding in
   `wide_part_writer.cr` and `wide_part_writer/wide_part_operation.cr`,
   `spec/wide_part_schema_binding_w257_spec.cr`.
3. Native witness owner: `scripts/support/materialized_view_transform_w257_fixture.cr`,
   `scripts/check_materialized_view_transform_w257.cr`,
   `scripts/verify_materialized_view_transform_w257.rb`.
4. Root: central requires, serialized gates, independent hostile review,
   evidence/ledger update and exact-path atomic commit after DoD.

Consumer inventory: bounded `rg -n 'write_uint64_columns|open_typed_reader|materialize_view_part'
src spec scripts` plus Luna's W257 source inventories. Existing N-column callers
in W245-W256 remain source compatible; the new schema binding is optional and
does not weaken their physical/type guards.
Batch count inventory: `rg -n 'WidePartTableBatch.new' src spec scripts` found
three normal scan sites and three manual test constructors (W76, fixed numeric,
nullable String). All normal sites receive exact counts; the manual constructors
retain their former argument contracts. These three specs join the guard suite.
Typed-selection inventory: `resolve_typed_ddl_selection` also serves the
materialized-value, public selection-identity, QBit, and projected scan paths.
Their existing `allow_unsupported_exact` and specialized downstream guards
remain intact; the new admission owner is not authority to bypass them.

## Implementation seal

Behavioral baseline observed through the guarded root probe: identity control
returned `{1, "alpha"}, {2, ""}, {3, "omega"}`; the non-identity view was rejected
by the exact W88 identity-projection guard without publication (exit 1).
Scratch probe: `/private/tmp/crystal-click-w257.nd5Urx/probe_w257.cr`.
The sandbox could not supply process-group inspection; guarded execution required
escalation. Initial require/Atomic-fixture failures were inconclusive, not RED.
The initial design seal admitted no capability. The final observed qualification
below supersedes that intermediate state, not the rejected surface above.
The initial 121-example DEBUG guard suite passed, but the native fixture then
exposed a typed-DDL handoff gap: offline selection rejected parameterized
Dynamic and a mixed Array/Tuple JSON+Dynamic column. A read-only root control on
the same physical part opened both through `WidePartTable.open_selected_typed`.
The next sealed move is a regression for that exact handoff and selected-source
ALIAS refusal, followed by the shared admission owner above. The failed native
cell is not a compatibility certificate; no fixture type may be dropped to
manufacture a green witness.
The guarded handoff regression then produced a behavioral RED: the positive
Dynamic/recursive-JSON selection failed in the offline DDL gate before callback,
and the DDL/part mismatch control hit that same gate before the intended exact
physical-identity check. Fixture errors about recursive shared profiles were
corrected to the existing single-stream contract and are not behavioral RED.
`OfflineTypedSelectionAdmission` now delegates to the existing owner grammars.
At that intermediate handoff repair, final qualification was still pending.
The virtual-path ALIAS control uses the
old admitted `JSON(t UInt8)` grammar; parameterized Object roots do not imply
wider virtual-path parsing. The native fixture retains all five column types.
Native ATTACH is a separate identity context: the fresh target assigns active
`all_1_1_0` to generated detached `all_9_9_0`. The raw CHECK capture must contain
exactly one completed CHECK per table; duplicate completed blocks are rejected,
including a raw zero followed by a forged green block. A root behavioral RED
demonstrated that the former parser overwrote the zero; replay now rejects it.
The next native attempt passed ATTACH/CHECK but failed whole-directory equality.
The measured delta is exactly one server-created
`invalidated_system_columns.txt` containing `_block_offset\n_block_number\n`
(28 bytes, SHA256 `7409424ab45090c1261e622f7423393905102e7e8cba36a6db88eb513ce1e06c`).
All generated files were unchanged. The sealed harness repair admits only this
exact absent-before/present-after addition, not arbitrary exclusions, file
changes, or payload normalization. Native RowBinary was not qualified by that
attempt; these failed cells are harness diagnostics, not compatibility evidence.
The fresh final-source DEBUG native cell
`/private/tmp/crystal-click-w257-native-debug-green.2AV10d` subsequently passed
ATTACH, CHECK and exact source/target RowBinary comparison (outer exit 0).
The root independently compared actual captures with a literal little-endian
encoder and rejected 25 finite value, truncation, process-exit, duplicate-CHECK
and ATTACH-snapshot controls; the 24 capture files were unchanged. This qualifies
only that pinned five-column DEBUG witness. At that intermediate point RELEASE,
final one-shot protocol probes and generated-byte equivalence were still pending.
The final qualification below closes those gates. Logs are under
`/private/tmp/crystal-click-w257.nd5Urx/` (`native-debug-green.log` and
`native-root-audit-debug.log`).

## Observed qualification

- The sealed ordered 29-file guard roster passed 159 examples in DEBUG and 159
  in RELEASE, with zero failures/errors/pending. RELEASE's final serial cohorts
  contain `[2,5,5,5,5,5,2]` files and `[14,48,25,37,18,15,2]` examples. Their
  ordered, nonoverlapping union is the same DEBUG roster. The two earlier
  memory-guard kills remain operationally inconclusive, not test results.
- Both final helpers built. Fresh native cells are
  `/private/tmp/crystal-click-w257-native-debug-green.2AV10d` and
  `/private/tmp/crystal-click-w257-native-release-green.CxCowI`. Each observed
  actual ATTACH, source/target CHECK=1, exact schema and exact RowBinary values.
  All four native process records per cell report exit 0, no signal and no
  timeout. The runtime is ClickHouse 26.10.1.1201/build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`, distinct from the clean shallow
  comparison source `ed30948f095ecb70679986d7d60e27ad770ae27a`.
- The finite native fixture has UInt64 key/score, parameterized Dynamic, a
  typed-only Object document, and ragged Array(Tuple(JSON, Dynamic)). Six source
  rows become four rows, with filtering and changed keys, scalar values,
  Dynamic values, document fields and recursive children. NULL, empty children,
  NUL and UTF-8 are retained. Source marks are `[2,2,2]+EOF`; output marks are
  `[2,2]+EOF`. The admitted witness uses ordinary with-size String streams,
  single-stream shared profile and BASIC discriminators; it is not an inferred
  Object shared-data or every-version/profile certificate.
- Root's final independent protocol probe passed six controls in each mode:
  no scan, break after the only batch despite receiving all rows, swallowed
  second scan, swallowed reentry, swallowed batch exception, and healthy
  transformed rows followed by escaped-handle refusal without deleting the
  successful publication. Aborted controls leave no detached/stage residue.
- Root's literal little-endian encoder agrees with actual source (257 bytes)
  and transformed target (184 bytes) captures. Twenty-five finite value,
  truncation, ATTACH-snapshot, raw CHECK, duplicate CHECK and process-exit
  controls per mode reject. Acceptance is rechecked; 24 capture files per cell
  remain unchanged. These are auditor controls, not exhaustive production
  corruption coverage or independent model replication.
- Actual generated DEBUG/RELEASE bytes agree in all 58 regular files, 7,358
  bytes per mode; the actual files also match their recorded snapshots. The
  server-created active-part marker is not a generated-file normalization.
- Final SHA256/size recheck found no drift in 66 records: 44 sealed source/spec/
  harness files, eleven tool/root-probe pins, eight comparison-source files,
  the byte-comparison probe and two helpers. Formatting, Ruby syntax and
  exact-path hygiene are checked separately before the atomic local commit.

Return pointers: [root-owned evidence](../.landmark/evidence/materialized-view-transform-w257.json),
[project status](PROJECT_STATUS.md), [modularization frontier](MODULARIZATION_FRONTIER.md)
and [landmarks](../LANDMARKS.md). The curated packet is an index to executed
commands/captures, not proof by its structure. The standard packet template and
validator are absent; root uses explicit shape/path/digest checks as a fallback.

## Remaining frontier and evidence lifetime

Owner-specific bounded appenders, general keys and partitions, additional
projection declarations, other aggregate state grammars, and remaining
physical context and layout handoffs remain open.
Existing nested Object Compact-like callback tapes and coordinate contexts are
reusable for bridging the remaining type products into top-level part framing.
The full types, MV, projections, and performance goal remains active. Memory
and throughput work follow storage compatibility.

Refresh after relevant admission/input/schema/owner/publisher/profile/fixture/
helper/compiler/native runtime changes or capture loss. Existing temporary
captures can decay; rerun the referenced bounded commands before reusing a
dependent compatibility claim. Exclusive catalog/destination ownership and the
non-guarantees above remain prerequisites.
