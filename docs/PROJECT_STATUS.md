# CrystalClick project status

For 0.10.1 see the [release notes](../CHANGELOG.md), [client quickstart](sdk-guide.md)
and [storage guide](library-guide.md). The dated reports below describe their
individual checkpoints. See [platform qualification](sdd/07-platform-qualification.md)
for the subsequent Linux publication checks.

## SDK · S8 production hardening, 2026-12-26

[S8 qualification](sdd/06-production-hardening.md) covers the five
[S1–S7 audit](sdd/05-production-audit.md) findings on ClickHouse 26.9.22.1,
26.11.1.2919 and 27.1.1.2331-testing. Review the decoder limits before
upgrading, keep a reconciliation path for uncertain writes and repeat the
checks for any new server or runtime profile. Earlier slice reports below
retain their original scope.

## SDK · S7 batch transfers

The [transfer guide](sdk-guide.md#batch-transfers) covers one-pass SELECT,
file, storage and embedded transfers, including synchronous Native and HTTP
destinations. [Operational limits](sdd/04-transfers.md) describe the
22-type RowBinary profile, reader-specific storage types, ownership,
publication and recovery after an uncertain write. The [S7 checks](sdd/02-reference-probes.md#s7-batch-transfers)
compare ordered bytes and stored rows on two real builds and exercise lost
acknowledgements, late corruption and a competing file creator. Offline
catalogs require quiescence. Embedded publication remains macOS-specific.

### S6 deployment

The [SDK guide](sdk-guide.md) covers Native pools, replica routing, pinned
sessions, HTTP/HTTPS, the Cloud transport profile, operational telemetry and
the optional crystal-db adapter. The [deployment contract](sdd/03-deployment.md)
lists defaults, limits and recovery actions. The [two-build checks](sdd/02-reference-probes.md#s6-deployment)
include real writes with lost acknowledgements and late SELECT failures.
The service TLS checks ran locally. A managed Cloud tenant remains untested.
Generate the searchable API with `python3 scripts/build_sdk_docs.py`.

### S5 Native INSERT

The [Native writer](sdd/00-crystal-click-sdk.md#writes-and-acknowledgement)
accepts typed rows, columns or ordered batches. A bounded inserter groups
batches in the background. Each group has one synchronous delivery receipt.
[Real server tests](sdd/02-reference-probes.md#s5-native-insert) on both
builds below verified exact MergeTree rows over TCP and TLS. Losing the
response after a visible write and disconnecting before upload both produced
`Unknown`. There was no replay. Server-side async acknowledgement, automatic
retries and exactly-once delivery remain outside S5.

### Native reads and inspection

The [Native client](sdd/00-crystal-click-sdk.md#typed-requests-and-delivery)
binds typed parameters and delivers a scalar, dynamic rows, Crystal records,
typed columns or batches through one TCP/TLS executor. The local
[QueryHandle](sdd/01-query-observability.md) reports progress, cancellation
and terminal state. [Server checks](sdd/02-reference-probes.md#native-client)
cover ClickHouse 26.9.22.1 and 26.11.1.2919 with client revisions 54429
and 54459. [Two-way Native IO checks](sdd/02-reference-probes.md#s3-type-matrix)
cover 22 nominal shapes. Other type trees and compression remain outside this
client profile. The [S4 Inspector](sdd/01-query-observability.md#s4-native-inspector)
observes a single coordinator, explains a SELECT and reads logged events,
processor timings and memory samples. [TCP/TLS controls](sdd/02-reference-probes.md#s4-native-inspector)
found a recorded plan on 26.11 and no plan capability on 26.9. Load balancers,
cluster attribution and automatic analysis remain outside S4. Storage
qualifications below retain their own limits.

## Current qualification

### Ordered parallel typed part scans

The catalog and direct typed reader can decode ordinary Wide and Compact
parts on isolated worker threads. Workers take distinct physical marks,
including marks within a single part. Callbacks keep the serial scan's part
order, row order, and offsets. This path covers direct primitive numeric
columns. See the [parallel scan profile and comparison](PARALLEL_TYPED_SCAN_FRONTIER.md).

### W303 LowCardinality(String) keys in typed JSON Maps

Reads and writes `JSON(payload Map(LowCardinality(String), UInt64))` on
Wide and on Compact MRK3/MRK4 with one-bucket SharedData MAP. The Map keeps
duplicate keys in order and supports empty granules. ClickHouse
26.11.1.2919 and Crystal agree on ordered RowBinary in both directions.
The default eight-bucket Compact SharedData layout remains outside this
profile. See the [typed JSON Map profile](OBJECT_DECLARED_LOW_CARDINALITY_FRONTIER.md#typed-json-map-keys-backed-by-lowcardinality-w303).

### W302 Ordered projections with parent row offsets

Caller-run MV transforms bind `SELECT key, _part_offset ORDER BY key`
to a Wide or Compact child with a physical `_parent_part_offset UInt64`
column. The binder checks each offset against the corresponding parent
row before publication. ClickHouse 26.11.1.2919 attached and checked all
four parent/child layout combinations, used the child for a covering
query, and used its index during a parent-only payload query. See the
[parent offset profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#parent-row-offsets-in-ordered-projections-w302).

### W301 Compressed Compact aggregate projection indexes

Compact MRK4 aggregate children use `primary.cidx` when the callback
sets `compress_primary_key: true`. Both parent layouts support
`data.mrk4` and `data.cmrk4`. State and key-only catalog reads check both
index hashes and compare every ordered UInt64 mark-start and terminal
tuple with the key data before yielding. All four combinations pass
`ATTACH PART` and `CHECK TABLE` on ClickHouse 26.10.1.1201 in both
Crystal build modes. See the
[compressed Compact index profile](PROJECTION_PUBLICATION_FRONTIER.md#compressed-compact-aggregate-projection-indexes-w301).

### W300 Compressed Wide aggregate projection indexes

Wide aggregate children use `primary.cidx` when the callback sets
`compress_primary_key: true`. Both parent layouts support either Wide
child mark format. The reader checks both index checksums and compares
the ordered UInt64 mark-start and terminal tuples with the key streams
before yielding a window. All four parent and mark combinations pass
`ATTACH PART` and `CHECK TABLE` on ClickHouse 26.10.1.1201 with both
Crystal build modes. See the
[compressed index profile](PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-indexes-w300).

### W299 Compressed Wide aggregate projection marks

Wide aggregate children use adaptive `.cmrk2` marks when the callback
sets `compress_marks: true`. Both parent layouts use the same child
writer and typed reader for plain UInt64 keys and Count, Sum, Min and
Max states. See the
[compressed mark profile](PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-marks-w299).

### W298 Ordered UInt64 group keys in aggregate projections

Both child writers accept an ordered list of plain UInt64 `GROUP BY`
keys with caller-computed Count, Sum, Min and Max states. ClickHouse
26.10.1.1201 attached and checked all four Wide/Compact parent and child
pairings with four keys. In the tested Wide child of a Wide parent, the
fourth key reduced selection from two of seven granules to one. Crystal
reopened stock and attached children and validated hidden key spans in
the Compact reader. See the
[ordered-key profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#ordered-uint64-group-keys-in-aggregate-projections-w298)
and [W298 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w298.json).

### W297 Two UInt64 group keys in a Compact aggregate projection

Both parent layouts publish Compact MRK4 children with two plain UInt64
`GROUP BY` keys and caller-computed Count, Sum, Min and Max states. Typed
aggregate scans validate both hidden key spans across all child marks.
ClickHouse 26.10.1.1201 attached and checked both pairs and returned the same
grouped values with and without projection use. In each tested key order,
the leading key selected two of five child granules and the interior pair
selected one. See the
[Compact two-key profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#two-uint64-group-keys-in-a-compact-aggregate-projection-w297)
and [W297 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w297.json).

### W296 Compact UInt64 aggregate projection publication from a materialized-view transform

Both parent layouts publish Compact MRK4 children with one plain UInt64
group key and caller-computed `sum(value)`, `min(value)`, `max(value)`,
and `count()` states. Each function can appear alone or with the other
supported functions in SELECT order. A state-only scan preflights the
hidden key and fixed-width state spans across child marks.
Debug and Release each passed 288 affected examples and a stock-child scan.
ClickHouse 26.10.1.1201 attached and checked both pairs. The tested key
filter read one of three child granules in each pair. See the
[Compact aggregate profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-uint64-aggregate-projection-publication-from-a-transform-w296)
and [W296 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w296.json).

### W295 Compact Count projection publication from a materialized-view transform

The callback can supply one plain UInt64 group key and `count()` through
`CompactPartProjection.precomputed_count`. Both parent layouts publish a
Compact MRK4 child. Debug and Release each passed 281 affected examples
and a separate stock-child scan. On ClickHouse 26.10.1.1201, both parent
layouts passed ATTACH, CHECK, exact state and index comparisons, and
forced projection queries. The key filter read one of three child
granules in both cases. Crystal reads across marks and across Wide and
Compact children. See the
[Compact Count profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-count-projection-publication-from-a-transform-w295)
and [W295 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w295.json).

### W294 Two UInt64 group keys in an aggregate projection

The callback supplies strictly ascending UInt64 key pairs and one state
per pair for each selected aggregate. Both parent layouts publish a Wide
child with the keys in GROUP BY order and a compound primary index. Debug
and Release each passed 187 examples. On ClickHouse 26.10.1.1201, both pairs
passed ATTACH, CHECK, exact state and index comparisons, and forced
projection queries. The second-key filter reduced the projection read
from two to one of four granules in each case. Crystal reopened each pair
for full and cross-mark reads. See the
[two-key projection profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#two-uint64-group-keys-in-an-aggregate-projection-w294)
and [W294 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w294.json).

### W293 UInt64 Min and Max projection publication from a materialized-view transform

The callback supplies one UInt64 `GROUP BY` key and the precomputed
`min(value)` and `max(value)` states, each over a plain UInt64 column.
Each extremum can appear on its own or alongside the other supported
aggregates. The writer stages the Wide child with its Wide or Compact
parent. Debug and Release each passed 168 examples. On ClickHouse
26.10.1.1201, both parent layouts passed ATTACH, CHECK, exact state reads,
forced projection grouping and offline full and cross-mark scans in both
modes. See the
[Min and Max projection profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#uint64-min-and-max-projection-publication-from-a-transform-w293)
and [W293 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w293.json).

### W292 UInt64 Sum projection publication from a materialized-view transform

The callback can supply `sum(value)` over one plain UInt64 target column,
alone or with `count()`, grouped by one plain UInt64 column. The writer
uses the ClickHouse state schema and SELECT aggregate order in a Wide
child of a Wide or Compact parent. Debug and Release each passed 132
examples. On ClickHouse 26.10.1.1201, both pairs with both aggregate states
passed ATTACH, CHECK, exact state reads, and grouped queries forced to use
the projection. The offline catalog also read both attached pairs in full
and across marks. See the
[Sum projection profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#uint64-sum-projection-publication-from-a-transform-w292)
and [W292 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w292.json).

### W291 Count projection publication from a materialized-view transform

The callback can return a Wide aggregate child for `GROUP BY` on one plain
UInt64 column with `count()`. The child stores one `AggregateFunction(count)`
state per group and can accompany a Wide or Compact parent. The writer checks
the count total against the parent row count and publishes both together.
Debug and Release each passed 115 examples. Both parent layouts passed native
ATTACH, CHECK, forced grouped reads, and offline full and window scans on
ClickHouse 26.10.1.1201. See the
[count projection profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#count-projection-publication-from-a-transform-w291)
and [W291 evidence](../.landmark/evidence/materialized-view-aggregate-projection-w291.json).

### W290 Projection publication from a materialized-view transform

Both MV transform output owners accept caller-computed Wide and Compact
children through `projections:`. The catalog matches each child to a plain
projection declaration on the target. The existing writers publish the
parent and its children together. Debug and Release each passed 95
examples. Both mixed pairs passed ATTACH, CHECK, exact queries, forced
projection selection, and offline reopen on ClickHouse 26.10.1.1201.
See the [transform profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#projection-publication-from-a-transform-w290)
and [evidence](../.landmark/evidence/materialized-view-projection-transform-w290.json).

### W289 Compact and mixed projection publication

Both part writers accept caller-precomputed Wide and Compact projection
children through `projections:`. The children keep their own schemas and
mark grids. The writer validates each child and publishes the whole parent
with its projection checksum entries in one rename. See the
[projection publication profile](PROJECTION_PUBLICATION_FRONTIER.md#compact-and-mixed-projection-publication-w289).
DEBUG and RELEASE each passed 125 examples across 15 spec paths. Both
generated mixed pairs passed native ATTACH, CHECK, exact RowBinary reads,
forced projection selection and Crystal reopen on ClickHouse 26.10.1.1201.
See the [W289 evidence](../.landmark/evidence/compact-projection-publication-w289.json).

### W288 Compact projection reads

The offline projection APIs read supported Compact and Wide children in one
selection. They use each child's mark grid and preserve the parent identity
in batches. The catalog accepts simple projection `WITH SETTINGS (...)`
overrides emitted by ClickHouse. DEBUG and RELEASE each passed 186 examples
across 24 spec paths. Both modes read stock Compact/Wide and Wide/Compact
pairs on ClickHouse 26.10.1.1201. See the
[Compact projection read profile](PROJECTION_PUBLICATION_FRONTIER.md#compact-and-mixed-projection-reads-w288)
and [evidence](../.landmark/evidence/compact-projection-reader-w288.json).

### W287 Projection checksum binding

W287 checks a selected Wide projection's manifest against the parent
part before full and window scans. A locally valid same-size replacement
with different recorded hashes fails before callbacks. Both Crystal build
modes read a stock Wide projection and pass ATTACH, CHECK, literal readback,
and forced projection selection for the library-generated Wide pair on
ClickHouse 26.10.1.1201. See the
[projection checksum profile](PROJECTION_PUBLICATION_FRONTIER.md#projection-checksum-binding-on-read-w287)
and [evidence](../.landmark/evidence/projection-checksum-binding-w287.json).

### W286 Compact materialized-view output

W286 adds Compact target publication to the caller-run MV transform. In a
supported unpartitioned MergeTree target with one ascending UInt64 key, the
callback can filter and rekey one source part and publish schema-bound output
to `detached`. With ClickHouse 26.10.1.1201, both Crystal build modes passed
ATTACH, CHECK, exact RowBinary comparison and reopen for four generated parts
each across plain MRK3/MRK4 and String S0/S1. See the
[transform profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-target-publication-w286)
and [evidence](../.landmark/evidence/materialized-view-compact-transform-w286.json).

### W285 public Compact reads

W285 exposes the W284 recursive `Array(Tuple(JSON, Dynamic))` profile
through `TypedPartTable` and `catalog[db][table][column].values`. The public
admission delegates to the recursive reader for canonical mixed declarations.
The tested Compact MRK3 part returns `StorageColumnValue` trees and aligned
typed keys. The tests exercise catalog row, String byte and Tuple cell limits,
an unsupported opaque Dynamic subtree on an empty table, and late-frame
corruption before any selected batch. DEBUG and RELEASE each passed 46
examples in the seven-spec cohort and one filtered W263 admission example.
See the [W285 public reads](COMPACT_RECURSIVE_DYNAMIC_FRONTIER.md#w285-public-compact-reads)
and [evidence](../.landmark/evidence/compact-recursive-dynamic-w285.json).

### W284 direct reader and writer

W284 qualifies a Compact recursive `Array(Tuple(JSON, Dynamic))` column
through `CompactPartWriter` and `CompactRecursiveJsonColumnReader`. The
Dynamic sibling has its own schema-path context and reuses BinaryBulk.
The reader authenticates the complete parent mark schedule before decoding
selected values.

On Crystal 1.22.1 / LLVM 23.1.4, DEBUG and RELEASE each passed 22 focused
examples and 683 affected examples. The latter cover 122 spec paths in
13 cohorts plus one separately filtered W263 admission per mode. One W217
projection assertion comparing the SSD alias with the canonical path passed
after setting canonical scratch paths. The original attempt is retained.

Against ClickHouse 26.10.1.1201, both build modes read eight stock parts
and generated eight parts accepted by ATTACH and CHECK, with matching
literal windows on read and reopen. The hostile review qualifies this
direct reader and writer for the tested MRK3/MRK4, BASIC/COMPACT, String
S0/S1 and V3 statistics matrix. See the
[W284 frontier](COMPACT_RECURSIVE_DYNAMIC_FRONTIER.md) and
[evidence](../.landmark/evidence/compact-recursive-dynamic-w284.json).

## Remaining work

1. **Projections.** Extend the aggregate profile to other group key types,
   additional state types, and further physical layouts. See the
   [projection publication frontier](PROJECTION_PUBLICATION_FRONTIER.md).
2. **Type and layout compatibility.** Pair reader and writer admission for
   remaining physical profiles of JSON/Object and legal recursive products
   involving Dynamic, Variant, LowCardinality, and Nested. Extend nominal
   types into the remaining layouts and cover additional serialized aggregate
   states. Qualify each admitted profile against native ClickHouse. See
   the [Compact recursive frontier](COMPACT_RECURSIVE_DYNAMIC_FRONTIER.md)
   and the [compatibility detail below](#important-remaining-boundaries).
3. **Materialized views.** Extend the bounded transform to additional keys
   and partitions, bounded output appenders, and additional projection
   declarations. See the [transform frontier](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md).
4. **Module boundaries.** Continue moving staged validation, physical stream
   binding, and granule orchestration into focused owners with stable public
   APIs. See the [modularization frontier](MODULARIZATION_FRONTIER.md).
5. **Memory and throughput.** Extend the [parallel scan comparison](PARALLEL_TYPED_SCAN_FRONTIER.md)
   across larger parts, codecs, types, and cache regimes. After type, MV, and
   projection compatibility, measure allocation and peak memory alongside
   throughput on representative workloads. Use matched measurements to
   evaluate the 10% speed advantage target over ClickHouse. See the
   [performance backlog](PERFORMANCE_BACKLOG.md).

## Previous qualification

W283 recursive Compact Variant Bulk composition,
VERIFIED / ROOT adversary ROBUST within the finite declared owner and native
interoperability scope (2026-10-16), over
`1da498c397cc7e1341b9964b43e07771736ecab4`. Variant BASIC/COMPACT prefixes and
bodies now compose through the admitted static wrappers inside recursive
Compact JSON, reusing BinaryBulk codecs and preserving per-path modes,
inherited occurrence counts and complete-parent authentication.

On Crystal 1.22.0 / LLVM 23.1.3, DEBUG and actual RELEASE each pass 682 examples
on the same exact 122-path affected roster across separately recorded sealed
runs, plus one separately filtered W263 admission example per mode. The
14-path format check passes. Fresh DEBUG/RELEASE native matrices each pass
8 stock/public-read plus 8 generated cells / 144 invocations, capture audit,
six actual-capture mutants, 64 independent literal windows and 192 bounded
MRK4 prefix/body checks. This is not a full-suite or all-type/layout claim.

The user-approved official full executable of the same ClickHouse
`26.10.1.1201` build is strictly pinned for new W283 captures; historical
stripped-runtime pins/results and W280/W281/W282 defaults remain separate.
Inputs, helpers and raw evidence are retained on `/opt/mldata_ssd/`. Released
compiler cache/tmp were removed (265,067,337 logical bytes, rebuildable);
source Git, runtime, helpers, native captures and raw logs remain. No push.
See the [W283 frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W283 evidence](../.landmark/evidence/compact-variant-bulk-w283.json).

## Historical W283 recovery and qualification checkpoints

The following records describe their stated checkpoints, including failures
and then-open gates. The current qualification above supersedes their status,
not their provenance. Old `/private/tmp` captures are missing; no historical
stripped-runtime pass is substituted for a fresh full-runtime capture.

Current recovery observations (2026-10-16): all 28 source files match their
pinned Git blobs; the expanded runtime matches its original hash. Exact
historical stripped-pin reproduction failed. Both helpers compile with Crystal
1.22; ROOT rechecked their hashes and build logs. The SSD path-policy tests,
Ruby auditor self-tests and corrected filtered W263 actual RELEASE example
pass. The first exact affected refresh stopped on its first guard kill: DEBUG
cohorts 1-3 pass 245 examples, but cohort 4 was interrupted at 49-percent
system free memory without a final summary. Later DEBUG and all RELEASE
cohorts were unrun at that checkpoint. No blind full retry or guard relaxation
is admitted. None of these observations substitutes for native captures.
The first LLVM23 basename recovery attempt was guard-refused before launch
at 36-percent system free memory (exit 75), despite an earlier 76-percent
sample. ROOT checked the SSD refusal log and its hash (`ae64ea`). A later
30-second guarded passive control completed normally (`7e763c`), justifying
one bounded same-tool strip. It ran successfully but produced a different
hash and size: the leaf-`clickhouse` hypothesis is now refuted for that exact
tool/input/flags (`98dfc7`). No native test ran.

The user authorized the authenticated official full executable of the same
ClickHouse `26.10.1.1201` build as the new W283-only oracle. A design-sealed
frontier amendment requires strict full-runtime byte/version/build pins in
both runner and auditor while preserving W280/W281/W282 and historical pins.
The canonical Ruby amendment now passes ROOT's independent selection GREEN,
pin/negative, path and instrumentation checks (`72ba78`, `691152`, `b09cbd`,
`6e6c5f`). At that harness checkpoint the 21 execution inputs were frozen at
`3afb2f65a1eedca426e1e2abfcd0d38c42b55a6c83f47929b1868047ff1a9532`;
all 14 original Crystal inputs and the three protected files are unchanged.
This is Ruby-only harness evidence, not a native pass.
The resumed regression batch stopped with 431 examples passing in nine
DEBUG cohorts (including 245 reused at identical source bytes); `types_3b`
ran 24 examples with one W217 alias-versus-canonical SSD path assertion
failure. Its value assertion immediately before that comparison passed.
ROOT checked the report and raw failed-cohort command/log hashes (`fa4e9e`).
A bounded repeat with canonical SSD `TMPDIR`/cache paths stopped before
`run_safe` after 40 then 58-percent memory snapshots: `RESOURCE_DEFERRED`,
not a guard exit or test result at that checkpoint.
ROOT matched its prepared command/report hashes (`a0b74b`); the final
20-input seal was unchanged. No production/spec change occurred. The canonical
harness freeze was then released for the scoped Ruby-only full-pin amendment.
After a later guarded passive control passed, the canonical-path repeat ran:
24 examples, zero failures/errors/pending, 19.70 seconds, 3,614,081,024-byte
maximum RSS, guard preflight 80 percent. ROOT checked its report, command and
raw logs (`fe8b28`). The path assertion passes without a production/spec edit;
the scoped DEBUG total at that checkpoint was 455 examples, preserving each
run's provenance.
The next dispatch initially aborted in its logging wrapper before guard/Crystal
execution; no test or resource event occurred. ROOT caught an output-pipe
defect in the proposed replacement with a nonempty-output falsifier (`445f87`).
The corrected direct-argv `Process.spawn` launcher passes ROOT's actual
stdout/stderr, exit7, signal143 and existing-log nontruncation checks (`d4b766`).
With the 21-input seal unchanged (`8e492b`), the remaining three DEBUG cohorts
then passed 163, 49 and 15 examples respectively. Scoped current-toolchain
DEBUG coverage is now 682/682 examples on the exact 122-path roster, assembled
from the separately recorded runs rather than a single fresh invocation.
The first RELEASE cohort was guard-killed at 50-percent system free memory
after a preflight of 82 percent; stdout is empty, so zero RELEASE examples are
completed and no library test failure is established. ROOT read the raw logs,
checked their hashes and independently resealed all inputs (`436cef`, `0d9a73`,
`b3f1ce`, `5ec695`). The batch stopped with no retry. A later read-only memory
sample was 39 percent (`490465`); heavy execution is deferred, not admitted by
one favorable instantaneous sample. The guarded auth/native command bundle is
prepared and independently reviewed (`c4b9cc`), but unlaunched at that checkpoint.
The full runtime
still matches its approved SHA-256 (`b1f8b1`). Current continuation outputs are in
`regressions/continuation-20261016.QQqwAZ` under the owned SSD task root;
the earlier refresh report remains in `regressions/refresh-20261016.7rjIq3`.
The first interrupted report is retained separately. Full native DEBUG and
RELEASE matrices and their audits remain required; none of these recovery
observations closes W283 or the full types/MV/projection/performance goal.

Latest bounded resource probe (2026-10-16): after a read-only 69-percent
sample, the unchanged guard admitted a 30-second passive control at
76-percent preflight; it exited zero (30.63 seconds real, 4,341,760-byte maximum
RSS). The single authorized full-runtime SQL identity attempt was then refused
before ClickHouse launch: free 39 percent <= 50 percent, launcher exit 75,
empty stdout and no auth-store files. It ran for 0.01 seconds with a
2,211,840-byte wrapper maximum RSS. ROOT read both raw logs (`5aa658`,
`a7713d`) and independently checked command/log hashes, empty auth/native
roots and the unchanged approved full-runtime size/SHA (`1ba53f`). Thus the
auth command is attempted, not authenticated; the native matrices remain
unlaunched. The passive control did not establish a durable resource window.
The bounded grant is exhausted; no retry, matrix, compiler or later workload
followed. All RELEASE cohorts and fresh native checks remain open. These are
resource/admission observations, not a library failure or a feature pass.

The next bounded investigation sampled the guard's exact parser five times at
fixed 0/5/10/15/20-second offsets: all observations were 78 percent. PATH
resolved to `/usr/bin/memory_pressure`; one PATH/absolute comparison matched.
This refutes command shadowing in that observed environment, not the earlier
pressure drop's cause. A separately authorized single fresh auth attempt then
passed: exact 67-byte version/build output, guard preflight 78 percent, exit
zero, 0.74 seconds real and 155,877,376-byte maximum RSS. ROOT checked the raw
stdout/stderr (`ee6eeb`) and the auth report (`0d42a4`, `ac113d`). The approved
full-runtime bytes and source pins are unchanged. ROOT also resealed the
21 execution inputs, 14 Crystal inputs, 122-path roster, 660-file census and
protected files (`1286bd`). The earlier refusal remains historical evidence;
the identity query alone does not qualify native compatibility.

The separately dispatched DEBUG native sequence produced exact results in all
8 stock and 8 generated cells, with 144 recorded invocations (128 ClickHouse,
16 helper). Its full-matrix capture audit passes. Instrumentation then exited
1 after its 13 Ruby-only controls and pristine capture audit passed, reporting
`stock_bulk_basic_mrk3_s0_create raw record identity/argv differs` during the
actual-capture mutation setup. This is not a guard event or an established
serde failure: all three preflights were 78 percent. The serial grant stopped
there; no literal/raw checker, retry, RELEASE native run or compiler followed.
ROOT read the report and raw instrumentation logs (`de1609`, `3e7888`,
`8d0f61`) and independently checked the auditor logs/hashes (`ac551e`,
`9c663e`, `838934`). ROOT reproduced the missing `pins!` initialization
(`d589e5`); raw path/argv agree with the summary and sidecar. The narrow
instrumentation-only lifecycle regression produced RED then GREEN, with
syntax passing. ROOT's full pure checker and independently seeded missing-pin
helper/restoration check pass (`a9b9a6`, `e23407`). The 21 inputs are resealed
at `e685469c592ad1d1198e2356f6925de00c69bcc85c703371bfa188a7106ce102`
(`469ad5`); Crystal/protected/guard bytes are unchanged. The separate exact
instrumentation/literal/raw serial followup then passed against the preserved
DEBUG capture: six mutants, 64 literal windows and 192 MRK4 prefix/body checks
(36 zero-Q, 60 uniform, 96 mixed). ROOT read all raw logs and checked their
hashes (`9e9653`, `cd7d3e`, `078ce3`, `823b16`, `1d129d`, `2f906f`,
`febb60`); the capture summary remains unchanged. The followup report is
`native-full-pin-prep-20261016/DEBUG-CHECKER-FOLLOWUP-REPORT-20261016.md`
under the owned SSD task root, SHA-256
`b8af18c33599604049eefa9b1b7d71602f32500eb6d5bb18a462e19313346c6d`.
This qualifies only the bounded DEBUG native slice, not a general independent
frame/checksum decoder or all-type compatibility. The separate exact RELEASE
native sequence then passed all five stages once serially: 8 stock and 8
generated cells, 8 healthy public-read cells, 144 invocations, the capture audit,
six actual-capture mutants, 64 literal windows and 192 MRK4 prefix/body checks
(36 zero-Q, 60 uniform, 96 mixed). ROOT independently read and hashed all ten
raw logs and the summary (`9b1a42`, `cc79f6`, `83b86d`). The report is
`native-full-pin-prep-20261016/RELEASE-RUN-REPORT-20261016.md`, SHA-256
`270c824991fd1f7027e602ff168645be2a4ae413871c51853ea33b39eb2c9877`.
Both native modes pass at this finite slice; all 13 current RELEASE regression
cohorts were open at that native checkpoint. The subsequent `compact_1`
continuation passes all 95 examples, without failures/errors/pending or guard
event (133.48 seconds real, 5,715,591,168-byte maximum RSS). ROOT checked its
raw logs and hashes (`7301ab`, `86470a`, `8c54cc`). The remaining 12 cohorts /
587 expected examples are authorized serially, stopping on first failure,
resource event or drift. Native success alone is not compiler resource evidence.
W283 remains IN_PROGRESS with no further native grant, commit or push.

Historical W283 observations (2026-10-14): W283 reuses
BinaryBulk value codecs and shared BASIC/COMPACT discriminator framing inside
the existing recursive JSON-free Bulk owner. DEBUG and actual RELEASE each
pass 682 examples over the same exact 122 affected paths, in 13 disjoint serial
guarded cohorts per mode. These are affected regressions, not the full suite.
The then-fresh native DEBUG matrix passed eight stock plus eight generated cells /
144 recorded invocations (128 ClickHouse, 16 helper) across BASIC/COMPACT x
MRK3/MRK4 x S0/S1, with CHECK/ATTACH/reopen and exact windows. The raw capture
audit passes; independent checks pass 64 literal windows and 192 raw Variant
prefix/body observations, and all six actual-capture mutations reject.

At that checkpoint the separately filtered W263 admission test reflected the intentional
recursive JSON owner expansion while retaining the shared prefix-free gate's
Variant rejection. Its corrected DEBUG check passes; its actual RELEASE check
was guard-killed before test execution. The RELEASE helper is built and pinned,
but its fresh native matrix was also guard-killed, with no final summary.
A later retry was preflight-refused at 35-percent system free memory before
any child launched; its fresh output root stayed empty. None of these
interruptions is a pass or an observed library test failure. The next fresh
retry was again guard-killed at 46 percent, leaving 26 completed
ClickHouse records but no matrix summary. Frozen execution inputs remain
unchanged. The 50-percent system-free-memory guard remains unchanged; pressure attribution
is unresolved and no unrelated processes were touched. See the
[continuation checkpoint](COMPACT_PART_WRITER_FRONTIER.md) and
[W283 IN_PROGRESS evidence](../.landmark/evidence/compact-variant-bulk-w283.json)
for exact inputs, passed cohorts and remaining RELEASE gates. No W283 commit
or push; the complete types/MV/projection/performance objective is unchanged.

Historical resource-block audit (2026-10-14): a fresh
guarded `/usr/bin/true` was refused at 35-percent system free memory before
any child launched (`8e29ea`). Source inspection confirms serial native cells,
not parallel matrix execution; the guard's system-free kill precedes its
separate process-tree RSS sample. Pressure attribution remains unresolved.
All ROOT runtime handles are terminal and delegated inventories are complete.
At that checkpoint the repeated blocker required a suitable guarded execution window or a
user-directed environment change. Do not launch another blind full retry,
weaken the guard, or promote W283 to qualified. The checkpoint preserves the
exact missing checks and the next proposed Dynamic composition probe.

Last qualified frontier: W282 recursive Compact LowCardinality Bulk composition is
VERIFIED / ROOT adversary ROBUST within its finite declared LC-owner and pinned
native interoperability scope (2026-10-14), over W281
`818f00b47e7cbb9c9e57cce532a46e940581d545`. Reuse existing BinaryBulk codecs
for LC scalar/Nullable-scalar leaves beneath static Array/Nested/Tuple/Map BASIC
inside JSON-free Bulk islands within recursive Compact JSON. Compile the whole
JSON/LC prefix phase before bodies; retain LC V1 prefixes at zero occurrences,
inherited Q/C, exact extents and complete-parent authentication. Share the bounded
LC record grammar with the old Compact normalizer; preflight logical ownership
and use transactional read-only grammar views.

DEBUG and actual RELEASE each pass 652 examples / the same exact 117 affected
paths, plus one separately filtered W263 admission example. Fresh native
DEBUG/RELEASE matrices each pass four stock plus four generated cells and 72
recorded invocations, CHECK/ATTACH/reopen and full/middle/last/EOF values across
MRK3/MRK4 x ordinary S0/S1. ROOT full raw audits pass, independent literal/LC
extent checks agree, six actual-capture mutations per mode are rejected, and
sixteen Ruby-only instrument seeds pass. These are finite compatibility
witnesses, not the full suite or a general independent JSON/frame decoder.
See [W282 evidence](../.landmark/evidence/compact-low-cardinality-bulk-w282.json)
and [frontier](COMPACT_PART_WRITER_FRONTIER.md) for exact commands, pins and scope.

Compact reader/writer already exist; the remaining work is not a second serde.
This LC owner does not widen all public Storage/Object/root typed-batch gates,
stateful opaque Variant/Dynamic/JSON/QBit/AggregateFunction or Map WITH_BUCKETS,
or all mark/layout combinations. Existing separate-owner support is unchanged.
Next: owner-specific compatibility/admission closure, Compact MV output and
projection-child write/read integration, then memory/performance. MV input may
already read Compact; MV output and projection children remain Wide-only.
Full goal ACTIVE; <=10% slowdown unmeasured. Protected W263 specs unchanged;
one local atomic feature commit, no remote push.

Previously qualified frontier: W281 prefix-free static Bulk parity inside recursive Compact
Array/Tuple/JSON is VERIFIED / root adversary ROBUST within the finite
static-owner/native interoperability scope (2026-10-14), over W280
`b8beb088a81c16a47aa32f4814c171d5e709ca7c`. Reuse the existing BinaryBulk
codecs for fixed-width leaves, Bool/String/empty Tuple and recursive
Array/Nested/Nullable/Tuple/Map BASIC, with admitted transparent Custom and
SimpleAggregateFunction storage children. Carry S0/S1 through ordered callbacks
and grammar-derived String0 extents; shared storage-schema admission transfers
trial budgets only on success. Nothing's local Bulk sentinel is not a native
MergeTree schema-admission claim.

DEBUG and actual RELEASE each pass 618 examples on the exact 113 affected
paths; RELEASE runs six disjoint serial guarded executables. The filtered
self-contained W263 case passes separately in both modes. Fresh native
DEBUG/RELEASE matrices each pass four stock + four generated cells, 73 recorded
invocations, ATTACH/CHECK and exact full/middle/last/EOF values: S0/S1 x
MRK3/MRK4, plain/MAP0/bucket-one/BASIC/Object-v3. ROOT raw audits bind 365
invocation sidecars per mode and reject eight real-capture negative controls;
fifteen seeded auditor controls pass. Independent bounded literal/mark
spot-checks complement the fixture-model-coupled auditor, not a complete
JSON/frame/CityHash decoder. See the
[W281 evidence](../.landmark/evidence/compact-static-bulk-w281.json) and
[frontier](COMPACT_PART_WRITER_FRONTIER.md).

Compact reader/writer already exist; this slice is not all-type/layout parity.
LowCardinality/Variant/Dynamic/JSON/QBit/AggregateFunction and Map WITH_BUCKETS
need their own stateful or context-bound obligations inside the new opaque
owner; existing support elsewhere remains unchanged. Static root and typed
Object carrier admission are separate gates. Next: remaining type/layout
owners, Compact MV output and projection-child composition, then measured
memory/performance. MV can consume Compact through the typed facade, but its
output writer and projection children remain Wide-only. Full goal ACTIVE;
<=10% slowdown unmeasured. Protected W263 specs unchanged; local atomic commit,
no push.

Previously qualified frontier: W280 bounded recursive Compact Array/Tuple/JSON traversal is
VERIFIED / root adversary ROBUST within the declared serialization/native
scope (2026-10-14), over W279 `9667d75842e1cbf7feae3ce8372776843f5740b8`.
It reuses Object and BinaryBulk codecs rather than adding topology-specific
serializer arms. Root-local Object prefixes precede schema-ordered DFS bodies;
each Array carries its own inherited occurrence domain, including zero rows.
The initial JSON-free Bulk family recursively admits UInt8, Array and nonempty
named/unnamed Tuple. Other ordinary/stateful leaves and Object layouts are not
automatically admitted by this traversal.

Fresh DEBUG and actual RELEASE each pass 455 examples on the exact 85 affected
paths (`48b3ba`, `4c11d8`); one separately filtered W263 admission case passes.
Fresh native matrices each pass ten stock and ten generated cells (`2ee6e1`,
`1a9ec5`): five literal shapes x MRK3/MRK4, plain/S0/MAP0/BASIC. ROOT's raw
audits each bind 180 records / 900 sidecars, native ATTACH/CHECK, literal
full/middle/last/EOF values and exact mark grids. Generated payload files are
preserved through ATTACH; exactly one pinned native invalidation sidecar is
allowed. A complete independent JSON/frame decoder, full-suite qualification
and the new shape/layout cross product are not claimed.

The Compact reader/writer already exist. The typed facade composes same-schema
Wide/Compact parts; its Compact backend opens one physical part at a time.
Writing remains create-only whole-part with sorted UInt64 keys. Compact may
feed an offline MV transform, but MV output and projection child readers remain
Wide-only. At W280, the next step was static-leaf parity through the generic Bulk owner,
remaining public carriers/layouts, then Compact MV/projections, then memory/
performance. The <=10% slowdown objective is unmeasured; full goal ACTIVE.
Protected W263 specs remain unchanged. Local atomic commit only, no push. See the
[frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W280 evidence](../.landmark/evidence/compact-recursive-arrays-w280.json).

Previously qualified W279 typed-Dynamic JSON child shared layouts remain
documented in the frontier and [W279 evidence](../.landmark/evidence/compact-child-json-writer-w279.json).
Their finite matching parent/child Object wire-4, SharedData v1/v2/v3 and S0/S1
coverage is not a full cross-product witness for the new W280 shapes.

Previously qualified frontier: W278 advanced shared-data JSON Compact writer is
VERIFIED / root adversary ROBUST within finite serialization/native scope (2026-10-13),
over W277 `865ff29c428e0cda2b8917fda420b24d4b5344b6`. Root JSON,
`Array(JSON)`, `Array(Tuple(JSON, UInt8))`, and `Tuple(JSON, JSON)` reuse the
existing recursive codecs for Object V3 SharedData ADVANCED/ADVANCED_CHUNKED,
two buckets, String0/String1, MRK3/MRK4, plain/compressed marks, and
BASIC/COMPACT. DEBUG and actual RELEASE each pass 302 examples / 59 affected
paths (`1fb9c8`, `552f3b`). Native stock+generated matrices each pass 32+32
cells in DEBUG and actual RELEASE (`68c4a3`, `f17865`); each full raw audit
passes 576 records / 2,880 sidecars; the stock-only audit passes 192 / 960.
Four negative controls reject. The read-only header check confirms Object v4,
the cell's actual shared-data version 2/3 and two buckets in 96 header
observations per mode
(80 MRK4 sites; MRK3 checks only root JSON at offset zero). The frozen W264
default-byte witness remains nine files / 17,902 bytes in both modes
(`6e8d11`).
At W278, typed-Dynamic JSON children remained MAP0/bucket1/shared-S0; W279
supersedes that restriction only for the matching sealed layouts above. W278 did
not qualify other carriers or layouts, MV/projection, full-suite, RSS or performance. The W277
advanced refusal is superseded only for these W278 owners. See the
[frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W278 evidence packet](../.landmark/evidence/compact-advanced-json-writer-w278.json).

Previously qualified frontier: W277 context String1 binding is VERIFIED / root
adversary ROBUST within finite serialization/native readback scope (2026-10-13).
DEBUG and actual RELEASE each pass
407 examples / 75 disjoint paths in two executables. Fresh matrices each pass
16 stock and 16 generated cells; String1 now reaches existing Dynamic/JSON
context owners, including the bounded typed-Dynamic Array-chain JSON child.
The frozen default String0 witness remains nine-file / 17,902-byte identical.
Root raw audits pass 80 records / 400 sidecars for stock-only and 256 records /
1,280 sidecars per full matrix. Exact SELECT expressions, tables, windows,
literal values, raw-row/roster mirrors, pins and captured/current active bytes
are checked; eight negative controls reject. Outer MAP_WITH_BUCKETS uses two
buckets; the typed-Dynamic Array(JSON) child remains MAP-only/bucket-one.
This is a finite exact-query oracle, not a general SQL/parser proof or full
type/layout qualification. Whole-part sorted UInt64-key only, no append.
See the [Compact writer frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W277 evidence](../.landmark/evidence/compact-context-string-writer-w277.json).

Previously qualified propagated static String1 Compact writer (W276, 2026-10-13):
VERIFIED / root adversary ROBUST within finite serialization/native readback
scope. The public writer accepts an optional trailing BinaryBulk profile,
String0 by default. String1 binds input, callback/body and propagated metadata
through the existing recursive codecs. At W276, explicit Dynamic/JSON contexts
under String1 rejected before staging; W277 supersedes that blanket guard for
the existing admitted context owners. Nominal/public-carrier guards are unchanged.

DEBUG and actual RELEASE each pass 274 examples / 52 disjoint paths in two
executables. Fresh matrices each pass four stock and four generated cells:
MRK3/MRK4 x plain/compressed, local full/middle/EOF reads, native ATTACH/CHECK
and independent literal windows. Finite witnesses include nested String,
named Tuple(Array(Nullable(String))), LC(String) and Variant(String, UInt64).
LC dictionaries still use their default String0 serializer. Root raw audits
pass 60 records / 300 invocation sidecars per matrix. Both stock and generated
parts have four data marks plus a zero-row EOF. The frozen String0 plain MRK3
witness stays byte-identical in both modes: nine files / 17,902 bytes.

Exact commands, pins, rosters and residuals are in the
[frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W276 evidence packet](../.landmark/evidence/compact-string-writer-w276.json).
This historical W276 slice did not qualify all-types/layouts, root
Array(Nullable(String)), Dynamic/JSON String1, full-suite, concurrent-part,
granule-only-I/O, RSS or speed
qualification. Whole-part sorted UInt64-key only; no arbitrary-key/append.
Source/runtime pins remain distinct; protected W263 specs remain unchanged.

Next: remaining stateful/profile/ownership layouts and public typed carriers,
then Compact MV/projection composition, then memory/performance. The <=10%
slowdown objective is unmeasured; full goal ACTIVE. Local commit/no push.

Previously qualified compressed Compact marks writer (W275, 2026-10-13):
VERIFIED / root adversary ROBUST within finite serialization/native readback
scope. `compress_marks : Bool = false` selects plain or LZ4-framed physical
marks independently of MRK3/MRK4. A separate owned-byte physical assembler
supplies actual filenames and physical/raw checksums; canonical grids and
recursive value codecs are reused. Bounds precede mark snapshots/encoding,
and metadata plus staged public readback agree before atomic publication.

DEBUG and actual RELEASE each pass 217 examples / 44 disjoint paths in two
executables. Fresh native matrices each pass four stock and twelve generated
cells: finite static and depth-2 JSON-in-Dynamic, MRK3/MRK4, plain/compressed,
JSON BASIC/COMPACT, CHECK plus literal full/middle/EOF. Root raw/record audits
and missing/extra invocation/wrong-table controls pass. The frozen plain MRK3
witness is unchanged in both modes: nine files / 17,902 bytes. Current source,
active-part and capture hashes agree; detached inventory is a captured
pre-ATTACH observation, not late physical attestation.

Exact rosters, commands, pins and residuals are in the
[frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W275 evidence packet](../.landmark/evidence/compact-marks-writer-w275.json).
This is not all-types/layouts, full-suite, independent decompression, concurrent
part, granule-only-I/O, RSS or speed qualification. LZ4 output uses literal
frames; no compression-ratio improvement is claimed. The writer remains
whole-part sorted UInt64-key, not arbitrary-key/append. Distinct source/runtime
pins are not a latest-version claim; protected W263 specs remain unchanged.

Next: remaining String/stateful/profile/ownership layouts and public typed
carriers, then Compact MV/projection composition, then memory/performance.
The <=10% slowdown objective is unmeasured; full goal ACTIVE. Local commit/no push.

Previously qualified compressed Compact marks reader (W274, 2026-10-13):
VERIFIED / root adversary ROBUST within finite transport/public integration
scope. The reader accepts checksum-declared `data.cmrk3`/`data.cmrk4` through
one schema-neutral adapter, reusing the canonical grid and recursive codecs.
Physical and canonical bounds, physical/raw checksum integrity, frame checks
and strict sidecar inventories precede exposure. Public typed/offline dispatch
recognizes declared and physical Compact-family hints without redirecting the
four valid Wide mark names. Selected checksums retain the actual mark filename.
No new logical type/profile/site or writer compression is admitted.

DEBUG and actual RELEASE each pass 275 examples / 29 disjoint paths in two
serial executables. Both fresh four-cell native matrices and root raw/record
audits pass: MRK3/MRK4 x plain/compressed, native CHECK/literal SELECT, canonical
byte equality, UInt64/MAX and typed-table full/middle/EOF coordinates. Each has
nine invocation records / 36 raw sidecars, with source/runtime/helper identity
and inventories rechecked. Native typed semantics cover UInt64 pk/value only;
String1/Array(Int32) are raw physical observations. Existing local Dynamic/
JSON compressed-mark integration controls are not a native JSON cross-product
proof. Source and runtime pins remain distinct, not a latest-version claim.

Exact rosters, final file hashes, commands, captures, instrument repairs and
audit digests are in the [frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W274 evidence packet](../.landmark/evidence/compact-marks-reader-w274.json).
This is not full-suite/all-types/layouts, concurrent-part, granule-only-I/O,
RSS or speed qualification. Historic W273 seals/counts below apply only to
that source state, not W274. The full goal remains ACTIVE.

At W274, next was compressed Compact marks writer (W275), then stateful/profile
layouts and Compact MV/projection composition, then memory/performance.
The writer remains whole-part sorted UInt64-key, not arbitrary-key/append.
The <=10% slowdown objective is unmeasured. Local atomic commit only/no push.

Previously qualified recursive Array-chain JSON ownership (W273, 2026-10-13):
VERIFIED / root adversary ROBUST for finite serialization behavior only. The
baseline is `c39487774c0aefdba95f966ac25f236116567b52`; final guarded source
recheck confirmed the held 609-file production seal
`78766bc34791de62d336ad3fa8ef18fd4f0ba9eea923474ede61e9e7b254cf03` and
all-2042-file source/spec/script seal
`32bf269693e24ee72107e5e2b6b6b53f6094d610e29e67db0a2721f20b709c32`. Root
also verified exact SHA-256 equality for all 12 protected/frozen files; the
three user-owned W263 specs were preserved. DEBUG and actual RELEASE each pass
979 examples / 158 disjoint paths in seven serial executables. Four native
matrices pass at 119 invocations / 476 raw files each with record, SQL-subject,
inventory, physical, mutant and pressure audits. Fresh W272 RELEASE regression
(106 invocations / 424 raw) and nine-file / 17,902-byte frozen-static guard pass
narrowly. The checksum-resealed nested count fault is independently byte-audited:
only its data/checksum files change, the exact size-lane mutation is isolated at
raw byte 589, and the selected production reader rejects trailing bytes after
the JSON occurrence schedule. Root's hostile review is ROBUST within this
finite serialization scope. Within the existing Object V3/wire 4, String0,
MAP0/one-bucket,
plain MRK3/MRK4, BASIC/COMPACT path, bounded `Array* → JSON` is qualified for
native descriptor depths 2/3 and local depth 4 only. This is not root-Dynamic
ownership or arbitrary wrappers/profiles. The reusable shape predicate checks
only exact Array-chain-to-JSON structure; existing recursive value codecs are
reused and per-level occurrences come from parsed sizes roles.

Exact run roots, summary hashes, cohort chunks, seals, and audit identifiers
are indexed in the [frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W273 evidence packet](../.landmark/evidence/compact-part-writer-w273.json).
SQL subject binding is a detached pre-ATTACH snapshot, not OS attestation.
Whole-grid JSON preflight can reject mark 0 after corruption in mark 3; no
granule-isolation claim follows. The guarded Crystal formatter check exited 1
without changing files; seven source/spec paths remain not format-clean. This
style-only residual is separate from the finite behavioral verdict. No
all-types/layouts, full-suite, RSS, speed, or global-completion claim is made.
The full goal remains ACTIVE: all types/layouts and MV/projections precede
optimization; the <=10% slowdown objective is unmeasured. Next: compressed
Compact marks, then advanced/chunked ownership. No push.

Previously qualified typed-Dynamic Array(JSON) Compact ownership (W272, 2026-10-13):
VERIFIED / root adversary ROBUST within the finite Object V3/wire 4,
String0/MAP0/one-bucket, plain MRK3/MRK4, BASIC/COMPACT witness. The recursive
Array/JSON codecs are reused; the physical coordinator now admits exactly one
Array(JSON) actual at the declared root typed-Dynamic site, with its sizes lane
and an exact bound child Object. Parent rows, selected arrays and JSON elements
remain separate counts; `[]` is not NULL. This is not arbitrary recursive JSON
ownership or a standalone/root-Dynamic input API.

DEBUG and actual RELEASE each pass 956 unique examples / 152 disjoint paths
in seven serial executables, zero failures/errors/pending. Both fresh native
matrices pass: two stock and four generated cells per mode, 106 authenticated
invocation records / 424 raw files each, exact six-tape/19-callback audits and
copy-only semantic child-version negatives. Fresh W271 RELEASE native/raw and
nine-file/17902-byte frozen static guards pass; frozen fixtures and three
protected W263 specs stay unchanged. Held source seals and distinct source/
runtime pins are recorded in the [frontier](COMPACT_PART_WRITER_FRONTIER.md)
and [W272 evidence index](../.landmark/evidence/compact-part-writer-w272.json).
No combined/full-suite/fresh-clone, universal-layout, RSS, granule-only-I/O or
speed-parity claim. Next: advanced/chunked/profile/mark layouts and deeper JSON
ownership, then Compact MV/projection composition, then memory/performance.
All types/layouts and MV/projections still precede optimization; <=10% slowdown
remains unmeasured and the full goal ACTIVE. Local atomic commit only/no push.

Previously qualified Dynamic-owned Compact JSON callback composition (W271, 2026-10-12):
VERIFIED / root adversary ROBUST within the bounded finite scope below. Scope
is the direct JSON actual arm of `payload Dynamic(max_types=1)` inside an
existing Object column, with an Object V3/wire
4, MAP0/one-bucket child, plain MRK3/MRK4, BASIC/COMPACT. DEBUG and actual
RELEASE each pass 941 unique examples / 148 disjoint paths in seven serial
executables (14 total), with zero failures/errors/pending. W271 stock/generated
native windows and the copy-only child-version negative pass independent record/raw
audits; exact scope, per-cohort counts and source/runtime pins are in the
[frontier](COMPACT_PART_WRITER_FRONTIER.md). Fresh W270 RELEASE native/audit,
nine-file/17902-byte static guard, original-capture audit and protected-file
rechecks also pass. This is not a full-suite, fresh-clone, universal-layout,
RSS, granule-only-I/O or performance claim. Full types/layouts and Compact
MV/projections still precede optimization; <=10% slowdown remains unmeasured
and the full goal ACTIVE. See the [W271 evidence packet](../.landmark/evidence/compact-part-writer-w271.json).

Previously qualified recursive typed-Dynamic Compact framing (W270,
2026-10-12): VERIFIED /
root adversary ROBUST within the finite native witnesses and affected cohorts.
Compact reader/writer already reuse recursive logical codecs; one physical
assembler owns granule-major data.bin, marks, metadata, compression and staged
publication. W270 adds typed Dynamic extent framing and a canonical-physical/
raw-logical callback-name bridge, not another value serializer or public API.
Independent read plans compare exact layout rather than object identity;
encoder identity and parsed-prefix statistical authority remain unchanged.
Legacy raw selectors and explicit physical selectors stay separate, without
fallback. Current writing is whole-part sorted UInt64-key writing, not
arbitrary-key or incremental append.

Four stock MRK4 cells and eight generated MRK3/MRK4 cells qualify typed
Dynamic Array(Nullable(Int64)) arms under root JSON, Array(JSON),
Array(Tuple(JSON, UInt8)) and Tuple(JSON, JSON), with five independent sites.
Profiles: Object V3 (wire 4), String0, MAP/one-bucket or MAP_WITH_BUCKETS/two-
bucket, BASIC/COMPACT. A separate generated Array(JSON) witness qualifies
Array(UInt8) in BASIC and both mark formats. Native windows are 6/2/1/0 rows
for the main matrix and 8/2/1/0 for UInt8; local COMPACT positives do not
qualify native UInt8 COMPACT. NULL is separate from SharedVariant counts.
Root authenticates 207 invocation quartets / 828 raw files and independently
checks marks, selected typed lanes/prefixes and literal local/native values.

Final DEBUG and actual RELEASE each pass 890 unique examples / 133 paths:
five disjoint affected cohorts contribute 876, six new focused paths 14.
The focused eight-path executable passes 34 with 20 overlapping examples.
Held final source seals; separate executables, not combined/full-suite/fresh-
clone GREEN. A checksum-resealed one-byte ArraySizes defect passes CHECK=1
but selected local/native reads reject; native exit 117 INCORRECT_DATA and
independent key/array controls are checked from raw captures. Fresh previous
Variant/LC/static/Dynamic native guards pass (249 invocations / 996 raw files).
Nine frozen static files, three protected W263 specs and all original 52
parts / 544 files / 756378 bytes are unchanged.

Next: Dynamic-owned JSON and remaining advanced/chunked/profile/mark layouts,
then Compact MV/projection composition, then memory/performance. Prior bounded
Wide/metadata MV/projections remain separately qualified. No all-type/layout,
granule-only-I/O, large-part/RSS or speed-parity claim; <=10% remains unmeasured
and the full goal ACTIVE. Source and native executable have distinct pins.
Local atomic commit only/no push; refresh on source/test/profile/compiler/
runtime/capture drift, temporary-evidence loss or widening. See
[W270 evidence](../.landmark/evidence/compact-part-writer-w270.json) and the
[writer frontier](COMPACT_PART_WRITER_FRONTIER.md).

Previous context-owned declared Compact JSON writer (W269, 2026-10-12): VERIFIED /
root adversary ROBUST within the finite Object V3 (wire 4), String0,
MAP/one-bucket and MAP_WITH_BUCKETS/two-bucket, BASIC/COMPACT, plain-MRK3/MRK4
witness and exact affected cohorts. `CompactPartColumn.json` explicitly binds
immutable `CompactJsonWriteContext` site plans to storage values. Own-file
input/callback/encoded-column owners reuse Object/Dynamic serde and existing
recursive occurrence grids; one physical assembler handles static/LC/Variant/
Dynamic/JSON. First-block statistics are supplied authority, not inferred from
the first mark or recomputed over the part. Later prefixes remain version-correct.

The native witness covers root JSON, Array(JSON), Array(Tuple(JSON, UInt8)) and
Tuple(JSON, JSON), five independent Object sites, typed UInt64/String paths,
ordinary Dynamic Bool/String/UInt64 arms, late shared values and zero-child
marks. It does not qualify every admitted recursive descriptor. At W269, OPEN:
nonempty Array(JSON) with typed Dynamic Array(UInt8) on MRK3 reaches a missing
physical body-owner handler and refuses before publication, with no staging
residue. W270 above qualifies that finite witness; the W269 guard alone
established safety, not recursive layout compatibility.
Dynamic-owned JSON and remaining advanced/chunked layouts remain open.

Focused specs pass 19 examples. Final serial DEBUG and actual RELEASE each pass
127 disjoint paths / 876 examples in five executables, zero failures/errors/
pending; no combined/full-suite/fresh-clone claim. Four stock MRK4 cells read
in Crystal; all eight generated mark/layout/mode cells pass ATTACH/CHECK=1
and literal full/middle/last/empty 6/2/1/0-row windows. Root authenticates
536 raw files from 134 native/helper invocations and separately audits all
generated tapes, prefix statistics, mark grids and EOF. Corresponding generated
MRK3/MRK4 decoded tapes agree; this is not compressed-byte or speed parity.

A copy-only resealed middle Object wire-version 4 -> 3 defect at byte 1193
passes CHECK but selected local/native reads reject semantically. Key/root
controls stay exact. Semantic staged readback also rejects changed Object
paths/values despite zero scalar bytes, and accepts separately decoded equal
values. Fresh Variant/LC/static/Dynamic native guards pass; nine frozen static
files, three protected W263 specs and all original captures are unchanged.
See [W269 evidence](../.landmark/evidence/compact-part-writer-w269.json) and the
[writer frontier](COMPACT_PART_WRITER_FRONTIER.md).

Next: broader MRK3 body framing, Dynamic-owned JSON, remaining layouts/profiles/
combinations and Compact MV/projection composition. Prior bounded Wide/metadata
MV/projections remain separately qualified. No all-types, granule-only-I/O,
large-part/RSS, allocation-order or speed-parity claim. Full types/MV/projections
precede memory/performance; full goal ACTIVE. Local atomic commit only, no push.
Refresh after relevant source/test/profile/compiler/runtime/capture drift,
temporary-evidence loss or widening.

Previous context-owned Compact Dynamic writer (W268, 2026-10-12): VERIFIED /
root adversary ROBUST within the finite plain-MRK3/MRK4, BASIC/COMPACT witness
and exact affected cohorts. `CompactDynamicWriteContext` snapshots each site's
actual roster, version and full first-block statistics;
`CompactPartColumn.dynamic_bulk` binds it explicitly. Existing recursive Dynamic
codecs and Variant framing are reused per granule, with separate own-file input,
callback/encoded-column and mixed-plan owners. One physical assembler handles
static/LC/Variant/Dynamic; Wide policy and unbound Dynamic refusal are unchanged.

The Compact descriptor/ordinary-arm callback guard is distinct from the common
SharedVariant scalar-envelope policy. Only String/UInt64 shared payloads and
an inserted static UInt64 key alongside Dynamic value columns are native-
qualified here. JSON/AggregateFunction/QBit shared envelopes and arbitrary
user-declared static-value/Dynamic interleavings are not newly qualified.

Final serial DEBUG and actual RELEASE each pass 66 disjoint paths / 478 examples
(202 writer + 108 LC + 59 Variant + 109 Dynamic), zero failures/errors/pending
with held seals and unchanged resource guards. Two stock MRK4 modes read in
Crystal; four generated mode/mark cells ATTACH/CHECK=1 and literal 12/4/2/0-row
windows pass. Root authenticates 316 raw files and independently checks the
629/645-byte decoded tapes and all 406 mark coordinates. An unsealed copy-only
version defect passes ATTACH but fails checksum CHECK; after resealing, CHECK=1
but selected Dynamic reads reject semantically. Independent clean controls pass.
Fresh Variant/LC/static native regressions and all nine frozen static files pass.
See [W268 evidence](../.landmark/evidence/compact-part-writer-w268.json) and the
[writer frontier](COMPACT_PART_WRITER_FRONTIER.md).

Next: context-owned JSON writing, remaining layouts/profiles/combinations and
Compact MV/projection composition. Prior bounded Wide/metadata MV/projections
remain separately qualified. No all-types, full-suite, granule-only-I/O, RSS or
speed-parity claim. Full types/MV/projections precede memory/performance; full
goal ACTIVE. Protected three W263 specs and original captures stay unchanged.
Local atomic commit only, no push. Refresh on relevant source/test/profile/
compiler/runtime/capture drift, temporary-evidence loss or widening.

Previous bounded recursive Compact Variant writer (W267, 2026-10-12): VERIFIED /
root adversary ROBUST within the finite BASIC/COMPACT, plain-MRK3/MRK4 witness
and exact affected cohorts. The public writer retains default MRK3 and adds
`variant_discriminator_mode`, default COMPACT. Recursive logical codecs and
the existing discriminator framing adapter are reused per granule; prefix/body
roles stay distinct and one physical assembler emits `data.bin`, marks and
publication metadata. Shared reader/codecs and Wide policy remain unchanged.

Final serial DEBUG and actual RELEASE each pass the same disjoint 52 paths /
369 examples (202 writer/consumer + 108 LC + 59 Variant), all zero failures/
errors/pending with held seals and unchanged resource guards. Native stock
MRK4 BASIC/COMPACT reads in Crystal, and all four generated mode/mark cells
ATTACH/CHECK=1 and return literal full/middle/last/empty 8/4/2/0-row windows.
Root authenticates 276 raw files, independently checks the 673/689-byte
decoded tapes and every MRK4/MRK3 coordinate. A resealed prefix mutant passes
CHECK but selected native reads fail semantically; native last/empty controls
remain exact. Local LC whole-grid preparation also rejects a late payload
read. Fresh LC/static native regressions pass; all nine frozen default-MRK3
files remain byte-identical. No combined/full-suite, all-types, speed or
granule-only-I/O claim. See [W267 evidence](../.landmark/evidence/compact-part-writer-w267.json)
and the [writer frontier](COMPACT_PART_WRITER_FRONTIER.md).

Next: context-owned Dynamic/JSON writer lifecycle, remaining recursive/layout/
profile qualification and Compact MV/projection composition. Prior bounded
Wide/metadata MV/projections remain separately qualified. Full types/MV/
projections precede memory/performance work; the full goal stays ACTIVE.
Three protected W263 specs and all original captures are unchanged/outside
staging. Local atomic commit only, no push; refresh after source/test/profile/
compiler/runtime/capture drift, temporary-evidence loss or widening.

Previous bounded Compact LC writer (W266, 2026-10-12): VERIFIED / root adversary
ROBUST within the finite plain-MRK3/MRK4 fixture and affected cohorts.
The public `CompactPartWriter.write_uint64_columns` keeps MRK3 as its default
and accepts explicit MRK4. Two small own-file owners separate callback events
from logical roles and per-column encoding. LC-containing columns reuse the
recursive AdditionalKeysOnly codec one granule at a time; stateless columns
retain their old whole-grid bytes. One shared physical assembler still owns
LZ4, marks/fold and staged publication.

Final serial DEBUG and actual RELEASE each pass 32 writer/consumer paths / 202
examples and 11 LC/reader/adversary paths / 108, all zero failures/errors/pending,
with held production/source-test-script seals and unchanged resource guards.
This disjoint 43-path union is not combined-executable or full-suite GREEN.
Stock LC String/Nullable/Array reads and generated MRK3/MRK4 native ATTACH,
CHECK=1 and literal 8/4/2/0-row windows pass. Root independently authenticates
132 raw files, the same 601-byte stock/generated decoded payload, every EOF
pair and all 55 MRK4 logical coordinates. A resealed middle prefix poison
raises semantic errors locally and in native SELECT even though CHECK=1;
unselected local `pk` and native last/empty windows remain valid. The old
static native probe passes and default MRK3 retains all nine frozen W264 files.
See [W266 evidence](../.landmark/evidence/compact-part-writer-w266.json) and the
[writer frontier](COMPACT_PART_WRITER_FRONTIER.md).

Next Compact writer boundary at W266: Variant, then context-owned Dynamic/JSON and
remaining type/layout/profile qualification. Compressed marks, arbitrary
codecs/profiles, incremental append, arbitrary table metadata and Compact
MV/projection composition remain open. Local generic admission is not native
qualification of every LC key type or recursive combination. LC selected reads
still use whole-grid preparation, not granule-only I/O. Existing bounded Wide/
metadata MV/projection support remains separately qualified. Full types/MV/
projections precede performance; the full goal stays ACTIVE, no speed-parity
claim, local atomic commit only, no push. Three protected W263 specs and the
52 original captures remain unchanged/outside this commit. Refresh on relevant
source/test/profile/capture/compiler/consumer drift or temporary-evidence loss.

Previous bounded Compact physical writer checkpoint (W265, 2026-10-12): VERIFIED / root
adversary ROBUST within the finite static/plain-MRK3/MRK4 witness and exact
affected cohort. `CompactPartWriter.write_uint64_columns` keeps plain
MRK3 as its default and admits explicit `mark_format: CompactMarkFormat::Mrk4`.
One format-neutral static backend reuses recursive logical codecs and owns
granule/column/callback assembly, LZ4 tape, marks/fold, staged readback and
exclusive publication. MRK4 persists the exact ordered callback sidecar and
uses the actual substream count, including zero-byte callbacks and every EOF
pair. The sidecar is validated exactly but omitted from native checksums.

Final exact 95-path DEBUG: 628 examples. Actual RELEASE passes the same disjoint
union in two executables: 32 writer/consumer paths / 202 examples and 63 reader
paths / 426, all zero failures/errors/pending. Held production/source-test-script
seals match across final runs. No combined-RELEASE or full-suite GREEN claim.
Fresh native default-MRK3 and explicit-MRK4 ATTACH,
CHECK=1 and literal full/middle/last/empty reads pass; independently INSERTed
stock MRK4 matches all 85 logical positions, the 8970-byte decoded tape and
saved/computed fold. Default MRK3 also matches all nine frozen W264 files.
Resealed child-slot and unchecked-roster mutants refuse locally but retain
native CHECK and exact values; do not report them as native rejection evidence.
See the [writer frontier](COMPACT_PART_WRITER_FRONTIER.md) and
[W265 evidence](../.landmark/evidence/compact-part-writer-w265.json).

Remaining work at W265: per-granule stateful lifecycle, then LC/Variant/Dynamic/
JSON and remaining recursive/profile combinations. W266 supersedes only that
checkpoint's LC boundary within its finite witness above.
Local static admission is not native qualification of every admitted type.
Compressed marks, arbitrary profiles/codecs, incremental append and Compact
MV/projection composition remain open. Prior bounded Wide/metadata MV/projection
support remains separately qualified. Full types/MV/projections precede
performance per the user's priority; the full goal remains ACTIVE, with no
speed-parity claim.

Current bounded recursive/public/offline Compact JSON qualification (W263,
2026-10-12): VERIFIED / root adversary ROBUST within the unchanged 48-part
native capture and four captured declaration shapes: root JSON, Array(JSON),
Array(Tuple(doc JSON, slot UInt8)) and Tuple(left JSON, right JSON). Plain
MRK3/MRK4, six captured layouts, S0/S1 and BASIC/COMPACT remain qualified at
their exact captured schemas. This is not arbitrary recursive/inner-role
compatibility. Public scans preserve carrier types and caller column order;
Compact-only offline `.values` uses cumulative checked result limits.

The exact 63-path cohort passes 426 examples in each final serial DEBUG and
actual RELEASE mode, zero failures/errors/pending. The focused native/adversary
run passes 65 examples; the Dynamic DDL regression cohort passes ten. The final
complete diagnostic exits 0 with 48 physical-layout/native-row successes and
48 readers / 192 operations. Independent site owners and exact parent lifecycle
reuse existing logical codecs. Seventeen new adversaries check association,
later corruption before callbacks, source/mark provenance and checked budgets.
The narrow W257 Dynamic whitespace comparison reconciles the already-admitted
W262 contract; unsupported/ambiguity guards remain. Production seals, original
captures, frozen positive pair and three protected specs are unchanged across
final verification. See the
[recursive/public evidence](../.landmark/evidence/compact-recursive-json-public-w263.json)
and [W263 frontier](COMPACT_JSON_READER_FRONTIER.md).

Known limitations: public preflight/reads can repeat whole-grid preparation
under cumulative transport limits; there is no granule-only-I/O, single-prepare,
large-part scale or RSS claim. Outer topology admission does not establish all
Object inner roles. Other schemas/owners and mixed Wide/Compact JSON `.values`
remain unqualified. Performance work remains deferred per user priority.

W265 extends the static MRK3 writer to plain MRK4; W266 adds bounded LC and
W267 adds recursive BASIC/COMPACT Variant lifecycle above. Logical serde, role
plans and value codecs are reused; Wide `.bin`/`.mrk2` envelopes are not
concatenated. W268 and W269 add the separately qualified context-owned Dynamic
and declared JSON writer witnesses above. Remaining layouts and Compact
MV/projection composition are still separate native-qualified boundaries.

Mixed-version/arbitrary-bucket/profile qualification, compressed marks, remaining
types/layouts, MV/projections and subsequent performance remain open. Full goal
ACTIVE; no full-suite/speed-parity claim, local atomic commit only, no push.
Refresh after source/test/profile/capture/compiler/consumer drift or widening.

## Earlier revision-scoped checkpoints

The following records describe the state at their own qualification revision.
Their former refusals and next steps do not override the current frontier above.

Previous bounded Compact writer checkpoint (W264, 2026-10-12): VERIFIED / root
adversary ROBUST within its static/plain-MRK3 witness. Exact 92-path DEBUG:
620 examples. Same disjoint union in actual RELEASE: 194 + 426, plus a
separately counted overlapping W264/W260 boundary of 37, all zero failures/
errors/pending. The combined RELEASE compiler hit the unchanged 12 GiB guard
before tests, not test GREEN or reader/writer runtime memory evidence.
Separately INSERTed stock Compact matches the decoded tape/fold; generated
ATTACH, CHECK=1 and literal full/middle/last/empty reads pass. Stale checksum,
fold-only sensitivity and resealed malformed-mark controls keep distinct
ATTACH/CHECK/SELECT outcomes. The then-open MRK4 writer is superseded only
within W265's finite scope above. See [W264 evidence](../.landmark/evidence/compact-part-writer-w264.json).

Previous bounded internal-reader qualification (W263, 2026-10-11): VERIFIED /
root adversary ROBUST for 36 root JSON cells. Existing Object/Dynamic v1/v2/v3
MAP on plain MRK3/MRK4 and v3 ADVANCED_CHUNKED on plain MRK4 are joined by
eight MRK4 MAP_WITH_BUCKETS/ADVANCED cells (Object wire v4, SharedData v1/v2,
two buckets), each with String-v0/v1 and Variant-BASIC/COMPACT. All admitted
cells match independent native rows and Float64 bits for EOF-first,
single-mark, cross-mark and full reads. This is internal root qualification,
not public, recursive or offline JSON admission.

The exact 45-path cohort passes 273 examples in each final serial DEBUG and
RELEASE run, zero failures/errors/pending. Existing recursive codecs and
source-authenticated owners are reused. Production changes only admit the
bounded shared layouts and preserve the early MRK3 non-MAP refusal; a
schedule-only wrong-error-class regression was caught by four native guards.
Fourteen new adversaries check callback reorder, late malformed structure,
deferred inner String-tag failure and rejected bucket-count mutation.
MRK4 MAP does not validate shared-value String-v0 envelopes at EOF; Advanced
checks its structural metadata, not eager inner BinaryValue semantics.
The earlier ordinary String-v1 extent guard and its cardinality limits remain.

The final authenticated diagnostic has 48 physical-layout/native-row
successes, 36 passing readers and twelve explicit MRK3 non-MAP
UnsupportedFormatError cells. Exit 1 is expected, not full-matrix GREEN.
A final copy-only gate reversal restores exactly eight capability errors
while all 41 old controls pass. Original capture inventories, sibling
manifests and three protected specs remain unchanged. See the
[shared-layout evidence](../.landmark/evidence/compact-static-json-mrk4-shared-layouts-w263.json)
and [W263 frontier](COMPACT_JSON_READER_FRONTIER.md).

Remaining frontier: twelve MRK3 non-MAP cells, mixed-version/arbitrary-bucket
qualification, compressed marks and recursive/public/offline JSON admission.
Existing Static/Dynamic Compact public readers retain their separate finite
profiles. Compact writing needs a physical coordinator and publication
backend; recursive value codecs are reusable, Wide `.bin`/`.mrk2` envelopes
are not. Full types/layouts, MV/projection composition and subsequent
performance remain required. Full goal ACTIVE; no speed/full-suite claim,
local atomic commit only, no push. Refresh after source/test/profile/capture/
compiler/consumer drift or scope widening.

Previous bounded internal-reader qualification (W263, 2026-10-11): VERIFIED /
root adversary ROBUST for three stock root JSON cells: V1/Dynamic-v1/MAP MRK3,
V2/Dynamic-v2/MAP MRK4 and V3/Dynamic-v3/ADVANCED_CHUNKED MRK4, all
String-v0/Variant-BASIC with eight rows and four two-row marks, plus a separate
four-row MRK3 BASIC Dynamic-NULL witness and a six-row MRK3 COMPACT Dynamic
frame witness with mixed, uniform-NULL and uniform-String marks. MRK3 derives
callback extents from descriptor/count grammar without inventing physical
substream names; MRK4 retains exact named extents and original saved-pair
coordinates. Own-file owners reuse recursive codecs, retain complete prefix
statistics, prepare the full selected column at EOF first and decode only
selected marks. There is no public facade, recursive or offline admission yet.

The COMPACT-frame extension refreshes the exact 39-path cohort: seven new cases,
five old NULL cases, 155 affected cases, 19 prior native cases and three unchanged
stock-root oracles. All 189 examples pass in each serial DEBUG/RELEASE mode,
zero failures/errors/pending. Complete raw tapes, three prefix callbacks and
eight ordered body bindings pin row-tag/uniform-tag framing, NULL omission,
zero-byte arm callbacks, following MAP boundaries and full/single/cross/EOF reads.
Malformed frame rows, mode/format, mixed/uniform tag 254 and later corruption
refuse without prepared publication. A copy-only one-tag-charge mutant fails
the all-NULL logical budget gate (19 expected, 18 observed); its other six
controls pass. Root adversary ROBUST within this finite root scope. All 504
original capture files, both sibling capture pairs and three protected specs
remain unchanged. See the
[COMPACT frame evidence](../.landmark/evidence/compact-static-json-mrk3-compact-w263.json)
and [W263 frontier](COMPACT_JSON_READER_FRONTIER.md).

The previous remaining frontier was other JSON profiles/layouts, String-v1, compressed
marks and the full 48-cell recursive/public/offline gate. MAP preparation checks
outer String framing, not nested value semantics; well-framed semantic errors
may fail only on selected decoding. Static/Dynamic Compact public readers remain
their separately qualified finite profiles, not general JSON admission. Compact
writing still requires a separate physical coordinator and publication backend;
recursive value codecs are reusable, current Wide `.bin`/`.mrk2` envelopes are not.
Remaining types/layouts, MV/projection composition and later performance remain
required. Full goal ACTIVE; no speed/full-suite claim, local atomic commit only,
no push.

The preceding CHUNKED checkpoint's five-path cohort passes 11 examples, the affected 23-path
cohort passes 155 examples and the six-path native MAP cohort passes eight
examples in each serial DEBUG/RELEASE mode, zero failures/errors/pending.
The unchanged original V3 filtered oracle also passes one example in each mode.
Independent literal rows/Float64 bits, exact statistics offsets, late selected
checksum corruption, valid-metadata callback reorder and detached prefix checks
pass. Advanced holders are source-only and request-local; every request,
including EOF, reauthenticates the full column. Implicit budgets are fresh per
request; explicit budgets remain cumulative. A same-object finite-limit
counter-reset ablation fails only the final aggregate-cap assertion. Runtime
foreign-source/role/unfinished guards and an explicit private-constructor
compile witness pass; removing privacy only in a copy type-checks the same
attack. Well-framed inner shared corruption is deferred to selected decoding;
late structural corruption refuses even at EOF before metadata publication.
Workspace reports include retained Compact callback/context/shard ownership
but exclude transitive prefix/plan/type metadata, hash capacity, decoder-internal
peaks and RSS. See the [CHUNKED evidence](../.landmark/evidence/compact-static-json-mrk4-chunked-w263.json),
[MRK3 MAP evidence](../.landmark/evidence/compact-static-json-mrk3-map-w263.json),
[earlier MRK4 MAP evidence](../.landmark/evidence/compact-static-json-mrk4-map-w263.json)
and [W263 frontier](COMPACT_JSON_READER_FRONTIER.md).

The NULL extension refreshes five new native/adversary, 155 affected, 19 combined
native MAP/CHUNKED and three unchanged stock-oracle examples in each serial
DEBUG/RELEASE mode, zero failures/errors/pending. Native complete raw-mark and
row literals pin NULL tag 255, persisted Dynamic rosters, full/empty statistics,
both zero-arm callbacks and following MAP extents. NULL rows still consume the
body budget; a non-NULL-only charge mutant fails the exact 20-versus-19 witness.
Checksum-valid tag 254, unknown mode 2 and later-mark corruption refuse before
prepared-state publication. Valid COMPACT mode remains unsupported. Root
adversary ROBUST within the named NULL witness; all 504 original capture files,
protected specs and source/runtime pins remain unchanged. See the
[NULL evidence](../.landmark/evidence/compact-static-json-mrk3-null-w263.json).

All three mandatory stock internal roots are qualified, not all combinations.
The MRK3 body walker now skips valid NULL in arm occurrence counts while charging
every row and preserving empty callbacks; unknown discriminator modes are corrupt.
At that checkpoint, COMPACT discriminator bodies and other profiles/layouts
remained open. Shared MAP preparation checks outer String framing, not nested value semantics;
well-framed semantic errors may fail only on selected decoding. Remaining
profiles/layouts and the full 48-cell recursive/public/offline gate stay open.
Remaining types/layouts, MV/projection composition and later performance remain
required. Full goal ACTIVE; no speed/full-suite claim, local atomic commit only,
no push.

Current inline prerequisite (W263, 2026-10-11): VERIFIED / root adversary ROBUST
within the existing authenticated advanced SharedData v2/v3 callback scope.
Preparation retains raw bucket/Copy owners and exact chunk-header spans without
decoding values; later decoding reuses the existing codec and exact operation
budget. Root observed a complete cross-source raw-artifact substitution RED;
only a source-validation factory can now create the holder, and both external
seal and generated-constructor access fail the explicit compile guards.

The isolated staged-source snapshot excludes the pending MAP reader/common
prefix changes. Its exact 21-file cohort passes 145 examples in each serial
DEBUG/RELEASE mode, zero failures/errors/pending; source hashes are unchanged.
Well-framed semantic corruption is deferred to decode, foreign owners and fresh
budgets refuse, and post-preparation Copy input mutation leaves values intact.
Not a full-suite, raw Compact framing, three-root/native/public JSON, complete
workspace/RSS or performance claim. See the
[phase evidence](../.landmark/evidence/object-shared-advanced-preparation-w263.json)
and [W263 frontier](COMPACT_JSON_READER_FRONTIER.md). Full goal ACTIVE;
performance deferred; local atomic commit only, no push.

Current metadata prerequisite (W263, 2026-10-11): VERIFIED / root adversary
ROBUST for exact callback-local split chunk-header spans only. One generic
parser loop preserves the legacy `read_split_records` result, post-preflight
allocation capacity and budget charges; the new span API records actual byte
offsets without manufacturing one callback per chunk or rebasing mark pairs.
Independent literal/multibyte/truncation and inherited prepaid-budget controls
pass with the old 18-file cohort: 140 examples in each final serial DEBUG and
RELEASE run, zero failures/errors/pending. Not the full suite or a native JSON
reader result. The cohort source snapshot includes the separately uncommitted
root-reader prefix seams; the exact evidence index records their hashes.

The three native root-reader cases and the 48-cell recursive/public/offline
gate remain open. The span value is metadata, not an authenticated physical
interval. See the [span evidence](../.landmark/evidence/object-shared-chunk-spans-w263.json)
and [W263 frontier](COMPACT_JSON_READER_FRONTIER.md). Full goal ACTIVE;
performance remains deferred and unqualified. Local atomic commit only, no push.

Current prerequisite (W263, 2026-10-11): VERIFIED / root adversary ROBUST within
the single-owner, already-preframed callback source and existing inline scope.
Own-file callback source, keyless Object prefix and prefix reader reuse the
recursive codecs with full inherited Object/Dynamic prefix statistics. Static
sites do not fabricate Dynamic keys. Exact retained physical-plan identity is
checked before generalized decoder/materializer plan, grid or body access;
legacy Inline registry-backed decoding remains supported.

The exact 18-file cohort passes 131 examples in each DEBUG/RELEASE mode, zero
failures/errors/pending; formatting and diff checks pass. Root observed and
fixed caller-budget consumption, foreign-owner and parser-reentry REDs before
the final refresh. This is not the full suite, native Compact JSON GREEN or a
memory/performance qualification. Parser reservation is not thread safety;
budgets/metadata are not rolled back and failed operations must be discarded.

Compact grammar framing over raw mrk3 tails and Complete static body statistics
offsets remain open. Next: sealed Compact framer/prepared reader, three actual
native roots including multi-chunk SharedData, then the unchanged 48-cell
recursive/public/offline target. See the [W263 frontier](COMPACT_JSON_READER_FRONTIER.md)
and [callback-prefix evidence](../.landmark/evidence/compact-object-callback-prefix-w263.json).
Full all-types/MV/projection goal ACTIVE; performance and <=10% parity deferred.
This prerequisite is a local atomic commit only; no push.

Current prerequisite (W263, 2026-10-11): VERIFIED / root adversary ROBUST within
the saved-pair and piecewise Compact Object path scope. A common coordinate
contract preserves Wide coordinates; its own-file Compact implementation binds
original whole-data pairs to authenticated ordered shards without rebasing.
Exact slot/grid/payload checks, callback endpoints and logical retained-owner
accounting pass four focused examples and the exact 12-file regression cohort:
90 examples in each DEBUG/RELEASE mode, zero failures/errors/pending. Not the
full suite, Compact JSON admission or a memory/performance qualification.

Compact JSON/Object remains IN_PROGRESS: the 48-cell stock baseline records
the current public refusals, and the internal-reader missing-API RED is observed.
The corrected DEBUG collector now passes a fresh 48-cell capture with actual
multi-chunk records at all five Object sites, persisted Array size callbacks
and exact mrk3/mrk4 tape agreement. Root independently authenticates 504 files,
48 raw CHECK successes and 384 literal rows; three report-contract seeds
reject. This is verified baseline instrumentation, not a JSON reader GREEN.
The next reader must consume full static Object statistics and Compact's actual
multi-chunk schedule, reuse existing codecs and preserve independent child grids.
See the [W263 frontier](COMPACT_JSON_READER_FRONTIER.md) and
[coordinate evidence](../.landmark/evidence/compact-object-coordinate-w263.json)
and [native baseline evidence](../.landmark/evidence/compact-json-w263-native-baseline.json).
Full all-types/MV/projection goal ACTIVE; performance and <=10% parity deferred.
This prerequisite is a local atomic commit only; no push.

Current public-reader qualification (W262, 2026-10-11): VERIFIED / root adversary ROBUST within
the finite Default-profile/plain-mark Compact Dynamic target, after the
live-baseline accounting falsifier and final two-mode refresh. New own-file
prefix traversal, immutable prepared-context and reader owners bind learned
partwide Dynamic rosters to the existing Compact lifecycle normalizer and
recursive BinaryBulk decoder. Existing typed carriers and public Compact/typed
table/offline `.values` consumers are reused. A bounded DDL whitespace bridge
preserves raw metadata and the unchanged strict declaration owner; no
serializer per container combination, Compact writer or performance rewrite.

The exact nine-path focused/regression roster passes 80 examples per
DEBUG/RELEASE mode with the native accounting fixture explicitly enabled,
zero failures/errors/pending; the portable roster has 79 examples. This is
not a full-suite claim.
Both final helpers build. Fresh eight-cell stock native matrices cover plain
mrk3/mrk4, String v0/v1 and Variant BASIC/COMPACT with root, Array(Tuple) and Map
Dynamic sites, SharedVariant values and empty/unequal child marks. Native
CHECK/schema/literal values and full/window/EOF-first/public/offline assertions
pass. All 84 native file pairs / 36,628 bytes and helper semantics agree across
modes; 234 regular capture files and 18 exact native aliases stay unchanged.
Root public-API late-version corruption and aggregate accounting controls pass
against both captures; injected estimates are not RSS/preallocation evidence.
Private alias-auditor controls and the Float64 literal-oracle controls pass.

Final source review found an omitted 2,634-byte live-reader baseline during
normalization. Root observed assertion RED, then the checked baseline observer
passed that regression and the final mode/native refresh. Cross-part
retained-cache aggregate limits are separately unqualified; the selected-reader
guard is scoped to one Compact part and logical estimates, not allocator/RSS.

First use validates the full selected-column prefix/grid including EOF/empty
selections. It is not lazy access or semantic authentication of every future
unselected payload. Logical budgets exclude total heap/RSS and caller snapshots.
Quiescent parts/trusted ancestry remain assumptions. The global serializer
profile still refuses valid mixed per-node layouts; recursion itself matches
ClickHouse's architecture, while effective context/state needs further work.
Comparison source `ed30948f095ecb70679986d7d60e27ad770ae27a` remains distinct
from executed CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.

Next: context-owned Compact JSON/Object binding, then remaining aggregate/SAF/
QBit/Geo layouts and effective profiles. Compressed Compact marks/writing,
parent `.proj` authentication, broader transform/projection composition,
general keys/partitions and facade decomposition remain open. Existing bounded
MV/projection seams are not native MV SQL execution, triggers or freshness.
Full goal ACTIVE; memory/performance and <=10% parity remain deferred and
unqualified. See the [W262 frontier](COMPACT_DYNAMIC_READER_FRONTIER.md) and
[root evidence](../.landmark/evidence/compact-dynamic-reader-w262.json).
Local atomic commit only, no push or speed claim.

Previous qualification (W261, 2026-10-11): VERIFIED / root adversary ROBUST within
the finite canonical-stock/common-profile Wide selected-column target. Already
admitted generic Array(Tuple) and Map readers reuse the common metadata proof;
ordinary multi-column tables no longer require two physical columns or a unique
external UInt64 sibling inside that profile. Exact selected stream identity and
escaped UInt64 sibling checks remain; no codec, typed carrier or writer changes.

The exact 100-path legacy roster passes 430 examples per DEBUG/RELEASE mode.
Both new W261 paths execute against fresh stock bytes: 443 distinct examples
across 102 spec paths per mode, zero failures/errors/pending. Final focused
commands include nine repeated legacy examples (452 executed final examples
per mode); not a full-suite claim. Both final formatted helpers build, and fresh
ten-column stock native cells pass full/window/EOF, typed tables, offline values
and logical budgets. All 85 files / 12,722 bytes per cell agree between modes.
Root runs two positives and 20 negative controls over actual captures; the
auditor separately passes 64 mocked controls. Originals remain unchanged.

W55's inherited reordered-roster test failure was reproduced at exact HEAD and
corrected without losing its missing-stream refusal. Root refuted its own
flattened `.mrk2` row-count hypothesis: all substreams carry outer rows, while
ragged child offsets use the other coordinates. Repeated raw JSON members are
last-wins in Crystal; rejection of those ambiguous members is not claimed.
Neither complete unselected non-UInt64 roster validation nor exhaustive
corruption, a second native codec, or source/runtime equivalence is claimed.

Context-owned Compact JSON/Dynamic and remaining aggregate/SAF/QBit/Geo layouts,
compressed Compact marks/writing, parent `.proj` authentication, broader
transform/projection composition, general keys/partitions and facade
decomposition remain open. Existing bounded MV/projection seams are not native
MV SQL execution, triggers or freshness. Full goal ACTIVE; memory/performance
and <=10% parity remain deferred and unqualified. See the
[W261 frontier](WIDE_RAGGED_SELECTED_METADATA_FRONTIER.md) and
[root evidence](../.landmark/evidence/wide-ragged-selected-metadata-w261.json).
Local atomic commit only, no push or speed claim.

Previous qualification (W260, 2026-10-11): VERIFIED / root adversary ROBUST within
the finite static Compact plain-mark typed-reader target. `TypedPartTable`
routes existing typed carriers across Wide and Compact candidates; the Compact
backend normalizes recursive prefix/body/suffix events into the existing
BinaryBulk decoder rather than adding serializers per type combination.
Own-file lifecycle/profile/lane/cursor/reader/facade owners expose ordinary
offline `.values`, typed scans, conservative UInt64-PK candidate pruning and
caller-run Compact source -> detached Wide transform output. Schema, complete
row grids and immutable requested schedules are checked before the first
callback; this is not authentication of every future payload.

The exact 84-path affected roster is commanded in DEBUG and RELEASE;
392 executed examples pass per mode, zero failures/errors/pending, in 28 DEBUG
and 46 RELEASE serial cohorts under the unchanged 12-GiB process-tree guard.
Original final RELEASE cohort
20 was killed before examples; its three files and the remaining tail were
requalified singly without source or guard changes. Both final helpers build.
Each fresh stock native cell passes the 11-part matrix: one Wide control,
eight Compact String-v0/v1 and Variant-BASIC/COMPACT combinations, and two
nested Array(LC)/Array(Variant) witnesses with zero and unequal child counts.
Literal values, windows/EOF, coordinates, catalog values, conservative PK
candidates plus a separate exact caller predicate, and detached transform
output readback pass. Root audits two positives and 56 actual-capture negative
controls; originals stay unchanged, native bytes and helper semantics agree
between modes. Each cell contains 174 native files / 60,888 bytes and 105
copied source files / 50,868 bytes. The audit reuses the pinned runner oracle,
not a second native codec. Root-authored normalizer controls and all 25
affected Crystal format checks also pass. Fixture-gated W177/W221 invocations
without examples are compile-only, not fresh native Count/SAF consumer checks.
This is not a full-suite claim.

Observer propagation, all-resident-reader baseline accounting and direct
metadata-owner census were repaired against root-observed REDs before the
final 108-input seal. The inherited empty-table bare `Nothing` refusal failure
was reproduced at exact HEAD and repaired at the shared table/catalog gate;
codec placeholder recursion remains unchanged. Lower-level Wide codec grammar
and recursive Nothing predicates are not native-storable-type validation.

Context-owned Compact JSON/Dynamic, aggregate states, SimpleAggregateFunction,
QBit and custom Geo, compressed Compact marks and Compact writing remain open.
Inherited Wide N-column Array(Tuple)/Map owner restrictions, parent `.proj`
reader authentication, transform/projection composition, general keys and
partitions, and broader facade decomposition also remain open. Existing Wide
projection publication and bounded caller-run MV composition are not native
MV SQL execution, triggers or freshness. Quiescent parts and trusted ancestry
remain assumptions; logical budgets are not total heap/RSS or caller-snapshot
bounds. Overall goal ACTIVE; memory/performance and the <=10% speed target
remain deferred and unqualified.

Comparison source `ed30948f095ecb70679986d7d60e27ad770ae27a` is separately pinned
from executed CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. See the
[W260 frontier](COMPACT_TYPED_READER_FRONTIER.md) and
[root evidence](../.landmark/evidence/compact-typed-reader-w260.json).
Local atomic commit only; no push or speed claim.

Previous qualification (W259, 2026-10-10): VERIFIED / root adversary ROBUST within
the qualified top-level Compact plain-mark physical-window target. The new
`CompactPartPhysicalContext` exposes owned per-column/granule shards from actual
`.mrk3` and `.mrk4` parts. Ten own-file physical, metadata and detached carrier
owners reuse the existing parser, checksum-sized resolver, mmap frame index,
payload authentication and decoder; no per-product value serializer is added.
Global slot order and equal coordinates preserve empty Array child streams.

All 15 sealed spec files pass 149 examples per DEBUG/RELEASE mode, zero
failures/errors/pending, and both helpers build. Two fresh native cells pass
actual CHECK=1/schema/full/middle rows for the three stock parts. The independent
raw Ruby byte oracle matches 70 physical windows per mode; the typed Wide
positive and exact typed Compact refusals remain unchanged. Root audits the
actual process/capture records, all 62 files / 14,643 bytes per mode and byte
equality across modes. Thirteen actual-capture controls reject per mode;
16 separate parser/LZ4 negatives and three positives pass. A zero-window
descriptor-budget RED was repaired before the final runs. Full suite not run.

CH builds its `.mrk4` roster by replaying prefix/empty-body/suffix callbacks,
not generic type-tree enumeration. The interval law is qualified against the
observed monotone grid and matching callback roster, not all serializers.
Parts must be quiescent, directory ancestry trusted; budgets bound logical
work, not RSS or caller snapshots, and only touched payloads are authenticated.
Typed Compact `.values`, compressed marks and Compact writing remain open.
Next: connect existing typed recursion to this physical/lifecycle context.
Remaining aggregate/type-layout products, parent `.proj` reader authentication,
transform/projection composition, general keys/partitions and broader facade
decomposition also stay open. Overall goal ACTIVE; memory/performance deferred.
Comparison source `ed30948f095ecb70679986d7d60e27ad770ae27a` is separately pinned
from executed CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. See the
[W259 frontier](COMPACT_PHYSICAL_CONTEXT_FRONTIER.md) and
[root evidence](../.landmark/evidence/compact-physical-context-w259.json).
Local atomic commit only, no push or speed claim.

Previous qualification (W258, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite static typed Wide selected-column admission target. One own-file
metadata owner removes unrelated two-column/unique-UInt64 constraints from
already supported typed Array, named scalar Tuple, LowCardinality(String) and
Variant(String, UInt64) readers. Exact sparse Default metadata and common
recursive Tuple fields are checked before unsupported-profile classification;
physical streams bind by unique exact identity, not roster listing order.
Existing codecs, public typed carriers and owned offline `.values` are reused.
Generic Array(Tuple), JSON/Dynamic layouts and public key policy are not widened.

All 28 sealed spec files pass 180 examples in each DEBUG/RELEASE mode, zero
failures/errors/pending; this is not the full repository suite. Both helpers
build and fresh reciprocal native cells complete all three processes with exit
0, empty stderr, no signal/timeout, raw CHECK=1, exact schema and full/middle
literal values. The seven-column witness includes an empty first Array mark,
nulls, duplicate LC values, both Variant arms and None; helper EOF/offline
checks pass. Root separately checks complete file inventories and 16 mark
streams per part. All 40 generated files / 6,517 bytes agree between modes.
Fourteen controls over actual captures plus 14 mocked oracle and three None
refusals pass; original captures remain unchanged. Harness/setup/environment
diagnostics are retained, not counted as compatibility evidence.

This is selected-column admission, not full type validation of every unselected
non-UInt64 sibling roster or general product/layout compatibility. Actual
top-level Compact event/mark framing, remaining aggregate/state laws, parent
`.proj` reader authentication, transform/projection composition, general
keys/partitions and broad facade decomposition remain open. Memory/performance
is deferred; overall goal ACTIVE. Comparison source
`ed30948f095ecb70679986d7d60e27ad770ae27a` is distinct from executed CH build
`d9bcb5ab007f0f6299f7f973f2642245bab3d028`. See the
[W258 frontier](STATIC_RECURSIVE_SELECTED_METADATA_FRONTIER.md) and
[root evidence](../.landmark/evidence/static-recursive-selected-metadata-w258.json).
Local atomic commit only, no push or speed claim.

Previous qualification (W257, 2026-10-10): VERIFIED / root adversary ROBUST within
the bounded caller-run, one-source-part transform and publication path. A
candidate-scoped typed scan feeds a caller callback; detached output keys and
existing `WidePartColumn` owners are checked against an exact target DDL roster
before the shared writer operation publishes a fresh Wide part. Five cohesive
owners separate target binding, detached transform output, typed selection
admission, one-shot part input and transform coordination. This reuses the
existing static BinaryBulk, Dynamic, Object and recursive owners; it does not
add per-type serializers or execute a ClickHouse query.

The sealed ordered 29-spec roster passes 159 examples in DEBUG and RELEASE,
with zero failures/errors/pending. The RELEASE run used serial cohorts of
14/48/25/37/18/15/2 examples; the combined-roster and first-14 compilation
attempts hit the unchanged 12-GiB process-tree guard before tests and are
inconclusive, not behavioral passes or failures. Both sealed helpers build. Fresh native
DEBUG and RELEASE cells complete all four calls with exit 0, including actual
ATTACH/CHECK and reciprocal source/target RowBinary. Six protocol controls per
mode pass; 25 negative auditor controls per cell reject. The 24 invocation captures per
mode remain unchanged. The detached `all_9_9_0` target is attached as fresh
`all_1_1_0`; the only permitted server-added file is
`invalidated_system_columns.txt` with exact bytes `_block_offset\n_block_number\n`,
and all original generated files remain unchanged. DEBUG/RELEASE generated
output agrees byte-for-byte: 58 files, 7,358 bytes per mode. The source
comparison at `ed30948f095ecb70679986d7d60e27ad770ae27a` is distinct from the
executed ClickHouse build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.

This does not establish SELECT equivalence, provenance, triggers, freshness or
source-byte immutability. General key/partition derivation, transform-produced
projection children, remaining type/layout/state products, parent `.proj` reader
authentication, Compact writing and broad facade decomposition remain open;
performance is deferred. Overall goal ACTIVE. See the [W257 frontier](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md)
and [root-owned evidence](../.landmark/evidence/materialized-view-transform-w257.json).
Memory/performance deferred; local atomic commit only, no push.

Previous qualification (W256, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite precomputed Wide projection publication target. The public
`WidePartProjection.precomputed` owner carries caller-computed rows, independent
UInt64 keys and a mark grid; the generic N-column writer accepts `projections:`.
The child planning and checksum-summary owners have their own files. Existing
column codecs are reused, all parent/child operation counters are shared, and
the complete staged parent is published exclusively after typed readback and
child-summary validation. No raw-file injection or nested projection is admitted.

The same ordered 29-file affected roster passes 163 examples in each DEBUG and
RELEASE mode, zero failures/errors/pending; both sealed helpers build. Two fresh
native cells establish stock public reads, library ATTACH/CHECK=1/exact schema
and literal rows, plus an actual forced `ReadFromMergeTree` projection-use
witness. The four-column fixture includes UInt64, String and Array(UInt16),
different keys/orders and parent [2,2,2] versus child [3,3] grids. Root independently
audits 12 streams per parent/child pair across four pairs; all 40 generated
files / 4,715 bytes per mode agree. Twelve raw-summary, eighteen nonzero-exit,
six raw CHECK=0 and ten false-EXPLAIN controls reject with original captures
unchanged. This is scoped qualification, not a full-suite/all-type/performance
or exhaustive corruption claim.

Physical publication does not compute SELECT or prove provenance/freshness.
Existing selected-projection readers still do not authenticate the parent's
`.proj` entry. General MV transformations, remaining aggregate/type-layout
products, Compact writing, broader facade decomposition and speed parity stay
open. See the [W256 frontier](PROJECTION_PUBLICATION_FRONTIER.md) and
[root-owned evidence](../.landmark/evidence/projection-publication-w256.json).
Overall goal ACTIVE; memory/performance deferred; local commit only, no push.

Previous qualification (W255, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite bitwise AggregateFunction storage target. The three exact unary,
version-zero, zero-parameter groupBitOr/And/Xor identities admit the twelve bare
integer types. One own-file argument policy plugs into existing descriptor and
fixed-state owners; OR/XOR empty states are zero and AND is all ones. Existing
recursive value/bulk/physical/Wide/table/offline owners are reused. No new
container codec or contextual-guard relaxation is added.

The same ordered 40-file affected roster passes 137 + 102 = 239 examples in
each DEBUG/RELEASE mode, zero failures/errors/pending; both helpers build.
Two fresh reciprocal cells establish stock direct/window/public-table/offline
reads and library ATTACH/CHECK=1/exact schema/raw RowBinary state bytes for all
36 root signatures and one ragged Array(Tuple) column. Actual empty aggregates,
signed/wide asymmetric bits, P=[2,2,2]+EOF and Q=[3,1,2] are included.
Root independently checks 41 streams per part across four stock/library parts.
All 90 generated files / 18,553 bytes per mode match by actual bytes. The 392
fixed-fixture raw audit controls, ten forged-green nonzero-exit controls and
six raw CHECK=0 controls reject; unmodified acceptance and captures are unchanged.
These audit controls do not certify exhaustive production corruption handling;
native CHECK supplies checksum acceptance.

This does not close other aggregate state grammars/shells/combinators, arbitrary
recursive layouts, Compact writing, RE2/SKIP REGEXP, native MV/projection writes,
broader facade decomposition or speed parity. Source comparison uses fresh
shallow `ed30948f095ecb70679986d7d60e27ad770ae27a`, distinct from the pinned
executed CH build. See the [W255 frontier](AGGREGATE_FUNCTION_BITWISE_FRONTIER.md)
and [root-owned evidence](../.landmark/evidence/aggregate-bitwise-w255.json).
Overall goal ACTIVE; memory/performance deferred; local commit only, no push.

Previous qualification (W254, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite complete root JSON Object V1/V2 Wide/MAP target. Existing recursive
value codecs and stream owners are reused. One shared layout gate admits wire
versions 0/2 with MAP/one bucket, while statistics reconstruction preserves
the chosen version. Decoded V1 legacy fields retain exact identity; fresh V1
writes use the actual path count. Both public inline exporters and descendant
preflight retain the local V3-only prefix boundary. No new value codec,
production class, dependency, version selector or layout default was added.

The same ordered 48-file affected roster passes 170 + 81 + 70 = 321 examples
in each DEBUG/RELEASE mode, zero failures/errors/pending; both helpers build.
Four reciprocal V1/V2 x DEBUG/RELEASE cells establish stock-part direct/table/
offline `.values` reads and library-part ATTACH/CHECK=1/exact schema/literal
values. Root independently parses 16 complete Object/Dynamic structures,
statistics and marks across eight parts. All 76 generated files / 10,713 bytes
per mode agree by actual bytes. Thirty-six in-memory raw controls and eight
CHECK=0 report controls reject at intended guards; unmodified acceptance and
12 capture snapshots remain unchanged.

This does not close legacy inline framing, recursive child layout products,
Compact writing, remaining aggregate families, RE2/SKIP REGEXP, native MV/
projection writes, broader facade decomposition or performance parity. Source
comparison is fresh shallow `ed30948f095ecb70679986d7d60e27ad770ae27a`, distinct
from the pinned executed runtime. See the [W254 frontier](JSON_LEGACY_MAP_LAYOUT_FRONTIER.md)
and [root-owned evidence index](../.landmark/evidence/json-legacy-map-layout-w254.json).
Overall goal ACTIVE; memory/performance deferred; no push.

Previous qualification (W253, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite JSON SKIP-path target. One own-file `JsonSkipPaths` preserves detached,
sorted/deduplicated raw policy identity through descriptors, SQL names, shared
budgets, root Object schemas and existing Dynamic bindings. Existing recursive
value and physical owners are reused. Scalar binary reads fully consume and
validate skipped values; stored bulk reads do not reapply text normalization.
The stock constructor conflict and binary lower-bound behavior are retained,
including their directional and final-prefix edge cases. Real SKIP REGEXP stays
refused pending RE2-compatible semantics; raw REGEXP path names remain a scalar
wire identity but cannot cross SQL-name-dependent reconstruction boundaries.

The same ordered 48-file affected roster passes 121 + 93 + 115 = 329 examples
in each DEBUG/RELEASE mode, zero failures/errors/pending. Both final helpers
build. Four reciprocal cells qualify V1/single and V2/sized profiles in both
modes for root Dynamic, Array(Dynamic) and root Object with SKIP. Eight native
and four helper calls establish ATTACH/CHECK=1/exact schemas/literal values and
stock-part direct/public/owned Dynamic or offline Object reads. Root reconciles
104 raw Dynamic structures, statistics, mark coordinates and typed/null/parent
lanes. Object structure metadata is presence/roster/snapshot-bound, not fully
independently decoded. All 572 generated files / 125,471 bytes per mode match by
actual bytes. Six in-memory identity/cap/value/statistics/roster/coordinate
forgeries reject at their intended guards; restored four-cell acceptance passes
with captures unchanged.

This is not arbitrary-layout/product, JSON text-ingestion, REGEXP/RE2, remaining
aggregate-state, Compact-writer, native MV/projection-write, server Active-state
or speed-parity closure. "Missing recursive combinations" means unbound or
unqualified physical plans/state/coordinate handoffs, not a missing serializer
for each Cartesian type product. See the [W253 frontier](JSON_SKIP_PATHS_FRONTIER.md)
and [root-owned evidence index](../.landmark/evidence/json-skip-paths-w253.json).
Overall goal ACTIVE; memory/performance deferred; no push.

Previous qualification (W252, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite shared raw
JSON-path identity target. `JsonPathSqlName` is the one-file presentation owner
for nonempty raw names, canonical SQL quoting/escaping, output measurement and
bounded token decoding. Embedded JSON descriptors, root Object declarations
and their Dynamic binding reuse it. Wire names and physical stream escaping
remain distinct; no per-product value serializer or new storage layout was
added. Embedded raw names retain their 256-byte cap; root Object names retain
their existing operation-budget limits. SKIP/REGEXP stays refused.

The same ordered 43-file affected roster passes 107 + 179 = 286 examples in
each DEBUG/RELEASE mode, zero failures/errors/pending. Both final helpers build.
Four reciprocal native cells qualify V1/single and V2/sized profiles in both
modes for root Dynamic, Array(Dynamic), and typed-only root Object. Eight native
and four helper calls establish ATTACH/CHECK=1/exact schemas/typed values and
stock-part direct/public/owned Dynamic reads or Object offline `.values`.
Root reconciles 40 raw Dynamic structures, statistics and mark coordinates,
typed/null/parent lanes and Array row sizes. Object structure metadata is
presence/snapshot-bound, not fully independently decoded. All 392 generated
files / 78,185 bytes per mode match by actual bytes. Six in-memory forged
identity/value/statistics/coordinate reports reject at their intended guards;
baseline and final four-cell acceptance pass, captures unchanged.

This does not certify arbitrary layouts, invalid-UTF-8 physical names, all
products, general JSON text normalization, SKIP/REGEXP, MV/projection writes,
server Active state, or memory/performance parity. See the
[W252 frontier](JSON_PATH_IDENTITY_FRONTIER.md) and
[root-owned evidence index](../.landmark/evidence/json-path-identity-w252.json).
Overall goal ACTIVE; memory/performance deferred; no push.

Previous qualification (W251, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite canonical JSON SQL-name and legacy Dynamic physical-handoff target.
One cohesive shared-parser method connects existing JSON descriptors and
recursive physical owners; no value codec per type combination was added.
The Count syntax parser recognizes JSON while its explicit state admission
fence remains closed. V3 defaults and existing container/value guards stay.

The same ordered 22-file affected roster passes 70 + 63 = 133 examples in each
DEBUG/RELEASE mode, zero failures/errors/pending. Both final helpers build.
Four reciprocal cells qualify V1/single and V2/sized String in both modes,
root Dynamic and Array(Dynamic), nonempty and unused JSON actuals, typed NULL,
and nested counter Dynamic structures. Eight native and four helper calls
establish ATTACH/CHECK=1/exact schema/values/types and direct/public/owned reads
of stock parts. Root reconciles all 40 raw structures, statistics and marks.
Actual bytes of 264 generated files / 44,885 bytes per mode match. Four forged
metadata/coordinate reports reject at the intended raw guards; physical specs
reject unused-child corruption even on empty selections/EOF before callbacks.

This is not full JSON, all version/profile products, native Compact, stock
re-emission, stock-root discovery, server Active state or a performance claim.
At that checkpoint, quoted/dotted JSON paths and SKIP/RE2 needed real
descriptor/physical semantics; W252 above qualifies finite raw-path identity,
while SKIP/RE2 remains open.
The legacy roster borrows one aggregate budget; pre-existing standalone parsing
and canonical rendering have separate bounded budgets. Broader facade
decomposition, remaining layouts/state families and native MV/projection
writes remain open. Same-lineage review is correlated. See the
[W251 frontier](JSON_SQL_TYPE_NAME_FRONTIER.md) and
[root-owned evidence index](../.landmark/evidence/json-sql-type-name-w251.json).
Refresh after relevant source/toolchain/runtime changes or capture loss.
Overall goal ACTIVE; memory/performance deferred; no push authorized.

Previous qualification (W250, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite persisted Dynamic V1/V2 target. The existing recursive serde and
physical/public handoffs are reused. One shared structure codec dispatches
legacy SQL-name rosters and mandatory unflagged statistics versus V3 binary
descriptors and optional statistics. The immutable owner preserves the version
and V1's ignored legacy maximum through re-encoding and statistics rebuilding;
text parsing borrows the same aggregate budget and inherited depth. Defaults
remain V3. There is no codec per container/type product.

The same ordered 30-file roster passes 87 + 46 + 60 = 193 examples per DEBUG
and RELEASE mode, zero failures/errors/pending. All four helper builds pass.
Four fresh reciprocal cells qualify V1/single String and V2/sized String in
both modes, not a full versions/profiles Cartesian product. Sixteen native and
sixteen helper calls establish ATTACH/CHECK=1, exact nominal schema, literal
values/types, stock re-emission/CHECK=1 and direct/table/window/candidate/offline
reads. Root independently parses all 48 raw structure streams and physical
marks. The 208 generated files / 32,219 bytes per mode agree by actual bytes.
Two post-snapshot private-copy mutations reject at the intended library/stock
guards; baseline and both byte-exact restored acceptances pass.

This closes finite adaptive Wide/BASIC legacy-version qualification, not all
Dynamic alternatives, mixed-version stock parts, native Compact, JSON SQL-name
grammar, aggregate states or MV/projection writes. The stock child site's
ordinary String/shared Int64 choice is valid and checked against its own exact
census; it need not match the library's ordinary Int64/shared String choice.
Source snapshot and separately pinned runtime are not the same identity.
Same-lineage review is correlated; raw root checks and guarded builds carry
the evidence. See the [W250 frontier](DYNAMIC_STRUCTURE_VERSIONS_FRONTIER.md)
and [root-owned evidence index](../.landmark/evidence/dynamic-structure-versions-w250.json).
Refresh after relevant source/toolchain/runtime changes or capture loss.
Overall goal ACTIVE; memory/performance deferred; no push authorized.

Previous qualification (W249, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite recursive Dynamic declaration/public-handoff target. A shared bounded
preflight now has an explicit DynamicBulk profile. The root-only Nested rewrite
is removed; ObjectJson defaults, inherited aggregate budgets, exact nominal
identity and bare Dynamic's legacy route remain. Existing recursive serde is
reused, not a codec per type product.

The same ordered 18-file roster passed 52 + 65 = 117 examples in DEBUG and 117
in RELEASE, zero failures/errors/pending. Both helper builds, seven-file Crystal
formatting, final Ruby syntax and the independent root raw audit passed. Four
fresh reciprocal cells (DEBUG/RELEASE x single/sized String) qualify five
Nested/Dynamic families, six Dynamic sites and BASIC Map(UInt64, Nested).
Sixteen stock calls establish library-write -> ATTACH/CHECK=1/exact nominal
schema, values and actual types, then stock-write -> direct/full-table/window/
candidate-mark/offline library reads. All 208 generated files / 32,021 bytes per
mode agree by actual bytes (single 94 / 14,487; sized 114 / 17,534).

The evidence excludes two corrected harness diagnostics (Ruby 2.6 API and
non-adaptive test settings) and one corrected root audit argv expectation.
The target stays adaptive Wide/BASIC; nominal JSON-containing declarations,
other layouts/versions/actual families and native MV/projection interop remain
open. Offline synthetic catalog reads do not prove server Active state;
logical value guards do not bound heap/RSS. Same-lineage review is correlated.
See the [W249 frontier](DYNAMIC_RECURSIVE_DECLARATION_FRONTIER.md) and
[root-owned evidence index](../.landmark/evidence/dynamic-recursive-handoff-w249.json).
Overall goal ACTIVE; memory/performance deferred; no push authorized.

Previous qualification (W248, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite static nominal Nested target. The N-column/public-consumer boundary
removes three over-broad predicates across two admission-owner boundaries;
the existing generic BinaryBulk declaration owner and recursive codecs are
reused. The legacy simple root-Nested carrier remains specialized. Rich
Nested(LC(Nullable(String)), Variant(String, UInt64), String), Nested under an
otherwise-admitted static parent, and recursive Nested children are in scope;
Dynamic/JSON-containing Nested and `Variant(Nested)` native product behavior are
not admitted by this evidence.

The final 28-file DEBUG roster passes 160 examples, zero failures/errors/pending.
The combined RELEASE compile was killed by the unchanged 12 GiB guard before
tests; splitting the same ordered roster without changing limits passes
23 + 43 + 44 + 50 = 160 RELEASE examples, zero failures/errors/pending.
Both helper builds, seven-file formatting, three Ruby syntax checks, final
10-control auditor self-test and 19-source-pin refresh pass.

Four fresh reciprocal native cells (DEBUG/RELEASE x single/sized profile) have
independent root raw audits and 16 stock calls: library-written parts pass
ATTACH/CHECK=1 with exact ordered six-column schemas, values and inner Variant
types; stock-written parts are read through direct, public-table and offline
library APIs. The 156 generated files / 25,067 bytes per mode agree exactly
(single 68 / 10,914; sized 88 / 14,153). Nine semantic controls reject at
their intended guards; the typed 272-entry capture inventory was restored and
the final baseline audit passed. Native projection interop is untested; only
the local selected-projection spec is covered. Same-lineage model review is
correlated, not independent evidence. See the [W248 frontier](STATIC_NESTED_HANDOFF_FRONTIER.md)
and root-owned [W248 evidence index](../.landmark/evidence/static-nested-handoff-w248.json).
The project goal remains ACTIVE; memory/performance is deferred, and no push is
authorized.

Previous qualification (W247, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite static recursive public-consumer target. Existing BinaryBulk serde
already composes the selected types; a new own-file canonical declaration owner
connects the generic static fallback to table batches, owned offline `.values`
and declared selected projection reads. Specialized carriers/owners stay first;
the legacy strict `WidePart.open_typed` facade is not generically widened.
Exact root String0/1 keeps its legacy carrier, with bounded single-stream byte
accounting and unique-name roster matching only for exact root String.

125 selected examples pass per mode (17 focused + 108 affected), both helpers
build, formatting and Ruby syntax pass. Four DEBUG/RELEASE x String0/1 fresh
reciprocal native cells and externally pinned raw audits pass: sixteen stock
SQL calls, generated ATTACH/CHECK=1/exact values and nested Variant types, stock
re-emission/CHECK=1, then library direct/table/offline reads of the stock part.
Actual bytes of 108 generated files / 16,293 bytes per mode match. Six raw
capture mutations reject at intended guards with byte-exact restored acceptance.
This is not whole-suite/all-product qualification, native projection interop,
stock-root offline discovery or a performance/RSS claim. See the
[consumer frontier](STATIC_BINARY_BULK_CONSUMER_FRONTIER.md) and
[W247 evidence index](../.landmark/evidence/static-binary-bulk-consumer-w247.json).

Overall goal ACTIVE; JSON/Dynamic/Nested contexts, remaining layout/nominal/state
handoffs, general key/partition metadata, MV/projection writes and broad facade
decomposition remain open. Recursive composition does not need a serializer
per wrapper product; the remaining seams are context, state, stream ownership
and qualification. Memory/performance stays deferred; no remote push.

Previous qualification (W246, 2026-10-10): VERIFIED / root adversary ROBUST within
the finite JSON-free root-Tuple Dynamic N-column target. Removed only the W245
adapter guard; existing recursive serde, registries, physical plans, operation
budgets and publisher are reused. Named and unnamed Tuple columns coexist in
one part, including a late populated Array(Dynamic), NULL and shared overflow.
An omitted selected Tuple serialization entry is legal; a present incomplete
entry still rejects. No per-product codec or mandatory metadata tree was added.

The same 33 affected files pass 215 examples per mode; both helper builds,
five-file formatting and Ruby syntax pass. Four final DEBUG/RELEASE x ordinary
String0/1 native cells and raw audits pass: sixteen stock calls, CHECK=1, exact
Dynamic actual types, five parent rows and all six ordered Array children.
Actual bytes of 98 generated files / 14,083 bytes per mode match. Seven root
authenticated-raw replay mutations reject with restored acceptance. This is
one-way library-write -> stock-read, not whole-suite, reciprocal or all-product
qualification. Bulk Dynamic physically remains BASIC; the Object/JSON mode
option does not switch that owner's discriminator layout. See the
[publication frontier](SCHEMA_WIDE_PART_WRITER_FRONTIER.md) and
[W246 evidence index](../.landmark/evidence/multi-column-tuple-dynamic-w246.json).

Overall goal ACTIVE; remaining nominal/layout/state handoffs, general key and
partition metadata, MV/projection writes and broad facade decomposition remain
open. Memory/performance stays deferred; no remote push.

Previous qualification (W245, 2026-10-10): VERIFIED within the finite schema-wide
Wide publication target; root adversary ROBUST within scope. The new
`WidePartWriter.write_uint64_columns` composes N typed value columns over one
sorted UInt64 key, common metadata/checksum envelope and exclusive publisher.
Four `WidePartColumn` factories select existing static BinaryBulk, Dynamic,
root Object and recursive JSON-bearing owners. Recursive serializers are
reused; no codec per wrapper product is introduced. Operation, typed inputs,
metadata/lane binding and publisher have cohesive own-file owners; broad
facade decomposition remains open.

The same 69 affected spec files pass 414 examples in each of DEBUG and RELEASE;
both final helpers, formatting and Ruby syntax gates pass. All eight final
native cells and independent raw audits pass, with 28 auditor controls per
cell. Each generated part combines all four owners; stock ATTACH/CHECK=1,
exact schema/values/child types and aggregate=1497 qualify 40 stock calls.
All 264 generated files / 38,584 bytes per mode agree by actual bytes across
four profiles. Its BASIC/COMPACT axis selects the Object/JSON operation mode;
W246 inspected the bulk Dynamic owner and corrected the earlier broader label:
that owner always emits BASIC. Neither mode is the Compact part layout. Ten additional
root semantic refusals and restored acceptance pass. This is one-way
library-write -> stock-read, not every admitted product or the whole suite.
See the [schema-aware publication frontier](SCHEMA_WIDE_PART_WRITER_FRONTIER.md)
and [W245 evidence index](../.landmark/evidence/schema-wide-part-w245.json).

Recursive logical/bulk composition and full physical qualification are distinct:
state/prefix ownership, parent-vs-child occurrences, stream/mark binding and
nominal admission still have boundaries. W245 removes the former mostly
two-column envelope seam without widening type grammar. Key/partition metadata,
remaining layouts/state families/owner handoffs and projection/MV writes remain
open. Value-lane read-validation budgets are shared; not all envelope/planning
work is aggregate-accounted, and exception cleanup is not crash recovery.
Overall goal ACTIVE; memory/performance deferred; no remote push. The shallow
comparison source `f25eb93a0b890a3b87df05eb34e2af1f933b4089` is a separately
pinned October 9 snapshot, not the runtime build or latest-at-completion claim.

Previous qualification (W244, 2026-10-09): VERIFIED within one finite prepared
JSON-bearing actual at a populated nested Dynamic site; root adversary verdict
ROBUST within scope. The existing recursive implementation passed the new
falsifier: production sources are unchanged from `8e11216`. Six focused and
56 affected regression examples pass in each of DEBUG and RELEASE. Both helper
builds and native captures pass; two generated `advanced_s0` / frame32 Wide parts
are read by stock ClickHouse across fourteen calls, with CHECK=1 and exact
actual/leaf types and values. Both independently executed raw audits pass all
thirteen self-tests. Thirty files / 19,475 bytes per part match by actual bytes
across modes. This is library-write -> stock-read, not arbitrary type/layout
compatibility, reciprocal W244 or a whole-suite claim. See the
[composition frontier](OBJECT_SHARED_JSON_FRONTIER.md) and
[W244 evidence index](../.landmark/evidence/object-nested-dynamic-json-w244.json).

Distinguish unqualified combinations from missing implementation: recursive
logical/bulk codecs already compose wrappers, but physical consumers still
have exact admission gates. At the W244 checkpoint the complete-part writer was
largely specialized to two-column UInt64-key slices; W245 now supplies a common
schema-aware envelope through the four qualified owner adapters above.
Key/partition metadata and projection/MV writes remain next. Additional legal
type products, Compact and aggregate-state families remain open. Overall goal
ACTIVE; memory/performance deferred; no remote push. The latest comparison
source is shallow snapshot `f25eb93a0b890a3b87df05eb34e2af1f933b4089`; it is not
the pinned runtime build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.

Latest qualified child Object ownership (W243, 2026-10-09): VERIFIED within its
finite prepared recursive JSON fixture, one-way library-write -> stock-read.
All 102 selected files pass 649 examples per mode; four native points qualify
64 generated Wide parts and 72 stock calls. Owner-local key collisions and
same-value wrong-type controls pass, and generated bytes match DEBUG/RELEASE
at each tested frame size. Commit `8e11216`; scoped root verdict ROBUST.
The [W243 evidence index](../.landmark/evidence/object-descendant-json-w243.json)
records pins and exclusions. Arbitrary products/layouts, reciprocal W243,
MV/projection writing and broad facade decomposition remain open. Overall
goal ACTIVE; memory/performance deferred; no remote push.

Previous recursive Dynamic ownership (W242, 2026-10-09): VERIFIED for the finite
`Tuple(JSON, Array(Dynamic(max_types=1)))` shared-path fixture in eight
shared-layout/String profiles and four DEBUG/RELEASE x frame32/frame64 points;
root verdict ROBUST within scope. The overall goal remains ACTIVE.
`ObjectSharedDynamicSiteCensus` reuses existing recursive serde, supplies each
nested Dynamic site's own cap/registry and exact prepared JSON bindings, and
retains descriptor-only empty sites. Shared MAP/document Dynamic siblings are
admitted outside JSON payload ancestry; borrowed APIs and JSON typed/runtime
Dynamic fences remain guarded. No serializer per container product was added.

The same 99 selected files pass 623 examples per mode (512 main, 99 isolated,
12 focused), zero failures/errors/pending; both helper builds and formatting
pass. All four native captures and frozen read-only raw audits pass. Each point
has sixteen fresh generated parts with exact native ATTACH/CHECK/schema/active
part checks, separate direct/full processes and exact child Dynamic type
queries. Same-value Int64(7)/UInt8(7) controls preserve JSON but distinguish
types; all six captured-output falsifiers reject in every audit. Actual bytes
of all 456 generated files agree across modes at each frame size (276,449 bytes
per mode at frame32, 227,074 at frame64).

The retained finite stock/generated Array(JSON) child-type oracle is now
independently queried in W242, including 112 populated children across sixteen
parts. Helper physical windows and native PK SQL predicates remain distinct.
This does not certify every wrapper product, deeper prepared child Object
Dynamic state, native cap-zero, all storage layouts or the whole test suite.
MV/projection execution/writing, general publication and broad facade
decomposition remain open; memory/performance is deferred. No remote push.
Details: [OBJECT_SHARED_JSON_FRONTIER.md](OBJECT_SHARED_JSON_FRONTIER.md),
[W242 evidence index](../.landmark/evidence/object-recursive-dynamic-w242.json).

Previous shared JSON composition (W240/W241, 2026-10-09): VERIFIED within eight
finite shared-layout/String profiles and tested guards; root verdict ROBUST
within scope. The overall goal remains ACTIVE.
Existing recursive child serde is reused; new owners compose scalar envelopes,
ordinary per-path Dynamic/JSON bodies, callback schedules and containing-Data
coordinates. The bounded target is the four shared layouts, Wide/LZ4/plain-mrk2
and two explicit String profiles. This does not admit every legal type product.

The same 98 selected files pass 611 examples in each of DEBUG and RELEASE,
zero failures/errors/pending, split into an 85-file main roster and thirteen
isolated JSON/Dynamic controls. The grouped compiler symptom also reproduces
on the clean baseline; this is not a whole-suite or compiler-fix claim.
Both final helper builds pass. All four DEBUG/RELEASE x frame32/frame64
coordinator captures complete eight profiles with both native negative effects
observed. All four complete raw audits and adversarial self-tests pass with
final auditor SHA `2751fc87f72522e2ec70821c7c8b7bc646fd03a92dc672ab8df2f25b29635a34`.
All 336 files in eight positive and two negative generated parts agree by actual bytes across
modes at both frame sizes: 224,893 bytes per mode at frame32, 183,845 at frame64.

Root independently calibrated generated CREATE/ATTACH/query/active-PART joins,
exact attached copies, all sixteen physical layouts and eight advanced
ordinary-JSON bindings. Failed full audits exposed internal Symbol/String key
joins and a summary field that the coordinator does not emit; these are
evidence-reader bugs, not native type refusals. A separate hostile check found
that an infrastructure failure could masquerade as the Copy read discriminator.
Qualification requires the actual bounded server read exception, not a timeout
or spawn failure. Exact compact-summary projections retain the fuller raw
checks. Captures remain immutable and both negative effects are observed in
each qualified point. The [W240/W241 evidence index](../.landmark/evidence/object-shared-json-w240.json)
records source/runtime/helper pins, exact gates, capture lineage and decay.
No remote push or immutable cryptographic execution provenance is claimed;
memory/performance remains deferred and the overall goal ACTIVE.

Recursive codecs already compose Array/Nested, Tuple, Map, Nullable, Variant,
Dynamic and LowCardinality within their admitted grammars. Missing intersections
are physical-owner, occurrence-domain and state-binding seams, not a need for
one serializer per wrapper product. The current native comparison establishes
logical values and selected-path actual descriptors/caps. Stock nested Dynamic
child types inside Array(JSON) were not independently cross-checked at that checkpoint against
native SQL; helper child-type witnesses are not a substitute for that oracle.
Details: [OBJECT_SHARED_JSON_FRONTIER.md](OBJECT_SHARED_JSON_FRONTIER.md).

Previous nominal Geometry recursive composition (W239, 2026-10-09): VERIFIED
within seven finite quiescent Wide/LZ4/Default/BASIC/plain-mrk2 profiles (root
hostile verdict: ROBUST within scope). Geometry is a closed Custom owner over
the source-fixed seven-arm Variant. Existing descriptor/scalar/bulk/physical
visitors and writer are reused recursively; no serializer per wrapper product.
Ordinary Variant sorting and direct Nullable/Variant TypeId restrictions remain
unchanged. Extracted fixed-order bodies cannot escape through public wire roots.

The same 93 affected spec files pass 492 examples in each of DEBUG and RELEASE,
zero failures/errors/pending. Both final helpers read seven stock profiles and
publish parts accepted by native ATTACH/CHECK=1, exact nominal schemas and
independent full/middle/empty RowBinary; separate raw audits pass. The six
recursive forms pass public typed scans/windows/EOF, while bare Geometry keeps
its established GeometryRow API. Independent semantic trees verify coordinate
bits and array topology, including a coherent x/y-swap falsifier. All 446
generated files match by actual bytes across modes: 61,240 bytes per mode.
Formatting checks for 25 changed Crystal files and four Ruby syntax checks pass.
Both auditors reject two copied-evidence false successes and seven in-memory
wrong-byte controls each; genuine, cloned and restored controls pass. This is
consistency qualification, not immutable cryptographic execution provenance.

The fresh separate depth-one October 9 source and native runtime have separate
pins. The stock capture has 35 native records: 30 successes and five expected
refusals. Direct Nullable(Geometry), Variant(Geometry, String) and
LowCardinality(Geometry) are native refusals, not merely missing child codecs.

Remaining: unqualified legal JSON/Dynamic/LowCardinality and other owner/layout
intersections, further JSON-bearing shared actuals, typed Object/Nested seams, further state
grammars, MV/projection analysis/writing and broad facade decomposition. Per-mark
transport still repeats indexing/decoding and may conservatively exhaust shared
budgets on large parts. No all-types/layouts, whole-suite, RSS or speed claim;
memory/performance stays deferred and the overall goal remains ACTIVE. Details:
[GEOMETRY_RECURSIVE_FRONTIER.md](GEOMETRY_RECURSIVE_FRONTIER.md),
[W239 evidence index](../.landmark/evidence/geometry-recursive-w239.json).

Previous nominal Custom Geo recursive composition (W238, 2026-10-09): VERIFIED
within finite quiescent Wide/LZ4/Default/BASIC/plain-mrk2 profiles (root hostile
verdict: ROBUST within scope). Seven closed nominal aliases reuse the existing
Tuple/Array scalar and bulk visitors; a Custom descriptor remains name-only.
Separate nominal-owner, declaration, structural-validation and writer-adapter
classes preserve alias identity, shared bounds and legacy bare typed APIs.
No serializer per wrapper product or performance rewrite is introduced.

The same 78 affected spec files pass 438 examples in each of DEBUG and RELEASE,
zero failures/errors/pending. Both final helpers read 13 actual stock profiles
and publish parts accepted by native ATTACH/CHECK=1, exact nominal schemas and
independent full/middle/empty RowBinary; separate raw audits pass. Direct bulk
coverage is 13 profiles; public owned `.values`, typed scans/windows and EOF
cover six recursive profiles. Bare specialized typed APIs remain local controls.
All 230 generated part files match by actual bytes: 27,478 bytes per mode.
Formatting checks pass for 41 changed Crystal files and all five Ruby scripts
pass syntax checks. Each auditor rejects six in-scope false-success probes and
passes genuine/restored controls. Coordinated alteration of all copies and all
matching witnesses is accepted: this is not cryptographic execution provenance.

Root RED checks exposed the public typed gate's missing dispatch, two unrelated
mixed-owner admission leaks, and three checksum-valid late shape defects. Final
controls preserve nominal names, budgets and rejection before first/EOF callbacks.
Native stock has 60 records: 54 successes, four Code 43 and two Code 50 expected
refusals. In particular LowCardinality(Point) and Nullable(array-backed Geo)
are upstream-illegal, whereas mixed runtime owners are separately unqualified.
Source is a fresh separate depth-one October 9 snapshot; runtime has its own pin.

Remaining: Geometry Custom and other legal runtime/layout intersections,
ordinary JSON-bearing shared actuals, typed Object/Nested seams, further state
grammars, MV/projection analysis/writing and broad facade decomposition. Per-mark
transport still repeats indexing/decoding and may conservatively exhaust shared
budgets on large parts. No all-types/layouts, whole-suite, RSS or speed claim;
memory/performance stays deferred and the overall goal remains ACTIVE. Details:
[CUSTOM_GEO_RECURSIVE_FRONTIER.md](CUSTOM_GEO_RECURSIVE_FRONTIER.md),
[W238 evidence index](../.landmark/evidence/custom-geo-recursive-w238.json).

Previous opaque AggregateFunction min/max state slice (W237, 2026-10-09):
VERIFIED within finite version-zero unary static-argument state and native
Wide/LZ4/Default/plain-mrk2 profiles (root hostile verdict: ROBUST within scope).
Dedicated argument-policy/Profile and state-layout owners distinguish original
fixed carriers, signed-length String states and Generic recursive child bodies.
Existing scalar/bulk/part consumers reuse that leaf; no serializer per product
or aggregate-function execution is added. Caller/shared budgets and depth are
retained, including complete-frame bounds for public raw-state construction.

The same 37 selected spec files pass 208 examples per mode with zero failures,
errors or pending. Both final paired modes and separate raw audits qualify
46 persisted min/max profiles (23 argument declarations). Actual stock parts
read through the library; generated parts pass native ATTACH, exact CHECK=1
and independent full/middle/zero RowBinary. All 552 generated files match by
actual bytes across modes (57,234 bytes per mode). Seven in-memory false-success
probes are rejected by the final auditor; genuine/restored controls pass.

Root constructor-bound RED exposed and closed an over-limit raw String-frame
acceptance gap. An initial native Code 79 was detached-path harness plumbing,
not a type refusal; fixing the copy/ATTACH contract did not relax payload or
oracle checks. Native Dynamic/Variant min/max argument refusals remain closed;
constructor-only and empty-Tuple source controls are not persisted profiles.
Source October 7 and runtime are separately pinned, not latest/same-build claims.
This is not whole-suite, all-type/layout, RSS or performance qualification.
Remaining legal owner/layout intersections, other aggregate state grammars,
MV/projection analysis/writing and large-facade decomposition remain open.
Memory/performance stays deferred and the overall goal remains active.
Details: [AGGREGATE_FUNCTION_MINMAX_FRONTIER.md](AGGREGATE_FUNCTION_MINMAX_FRONTIER.md),
[W237 evidence index](../.landmark/evidence/aggregate-minmax-w237.json).

Previous recursive Dynamic/QBit composition (W233, 2026-10-08): VERIFIED within
finite quiescent Wide/LZ4/Default/plain-mrk2 prepared Dynamic V3/BASIC profiles
(scoped verdict: ROBUST). Static Array/Tuple/BASIC Map/nominal Nested and legal
Nullable/Variant descendants reuse QBit leaf serde and recursive visitors.
Dedicated admission and occurrence-schedule owners bind Dynamic's sparse arms
to nested element/Variant axes; staged writing and typed full/window consumers
share exact declarations, including shared scalar overflow and empty values.

The same 52 affected spec files pass 345 examples per mode. Both paired native
modes and independent raw audits qualify three fixed root/carrier/forced-shared
profiles: 43 records per mode, comprising 13 reused stock records and 30 fresh
helper/native records (73 distinct processes across modes). Public reads,
publication/readback, native ATTACH/CHECK and literal full/middle/zero RowBinary
agree. All 206 generated part files match by actual bytes across modes.
Corrected checksum-valid fixtures require semantic diagnostics; omitting the
new hook fails all six late-corruption controls, and byte-exact restoration
passes. Both audits reject six coherent CHECK/status-label forgeries apiece
and pass after each exact restoration. Final formatting, Ruby 2.6 syntax and
selected source/spec/harness/helper hash checks pass.

This does not admit every product or physical version. JSON/Object QBit paths,
mixed runtime-owned siblings, LC(QBit), aggregate arguments and unqualified
Compact/sparse/custom layouts retain guards. Shape validation is not unseen
payload authentication; logical caps are not RSS/throughput guarantees. The
source and runtime are separately pinned. Ten JSON controls pass individually;
their grouped Crystal Proc-alias compilation symptom also reproduces on clean
W232 and remains open. No whole-suite or compiler-fix claim is made.
General MV/projection writing/execution and large-facade decomposition remain
open, memory/performance stays deferred, and the overall goal remains active.
Details: [DYNAMIC_QBIT_RECURSIVE_FRONTIER.md](DYNAMIC_QBIT_RECURSIVE_FRONTIER.md),
[W233 evidence packet](../.landmark/evidence/recursive-qbit-dynamic-w233.json).

Previous static Variant/QBit composition (W232, 2026-10-08): VERIFIED within
finite quiescent Wide/LZ4/Default/plain-mrk2 profiles with BASIC Variant/Map/
Nullable serialization (scoped verdict: ROBUST). Existing leaf serde, generic
recursive visitors, physical binding, staged writer and typed consumers are
reused. A Variant adds discriminator-derived sparse child axes to the existing
complete occurrence schedule; no per-product codec is introduced.

The same 66 affected spec files pass 470 examples per mode; the focused DEBUG
gate passes 16. Both fresh native modes and separate raw audits qualify three
fixed profiles and 54 raw process records per mode. Stock reads, library part
publication, native ATTACH/CHECK and independent full/middle/zero RowBinary
agree, including typed EOF preflight. All 130 generated files match by actual
bytes across modes. An omitted-schedule seed fails four late discriminator/
plane/size corruption controls; exact restoration passes. Each audit rejects
six coherent CHECK/status-label forgeries and passes after every restoration.
Final formatting, Ruby 2.6 syntax and selected-input/helper hash checks pass.

This is static recursive reuse, not all combinations or physical versions.
Neutral descriptor acceptance does not admit mixed runtime-owned sibling
persistence. Dynamic/JSON/Object QBit products, LC(QBit), aggregate arguments,
Nullable(Array/Map/Nested), Compact/sparse/custom and unqualified versions
retain their narrower guards. Shape checks are not unselected-payload
authentication; logical work bounds are not RSS/throughput guarantees. Source
and runtime remain separately pinned. Memory/performance, general MV/projection
execution/writing and broad facade decomposition remain deferred/open; the
overall goal remains active. Details:
[RECURSIVE_QBIT_FRONTIER.md](RECURSIVE_QBIT_FRONTIER.md),
[W232 evidence packet](../.landmark/evidence/recursive-qbit-variant-w232.json).

Previous recursive QBit static-product slice (W231, 2026-10-08): VERIFIED within
finite quiescent Wide/LZ4/Default/plain-mrk2 profiles with BASIC Map/Nullable
serialization (scoped verdict: ROBUST). Array, Tuple, Map keys/values, nominal
Nested and eligible Nullable(Tuple) reuse existing QBit leaf serde through one
path-keyed static site roster and complete occurrence schedule. Reader, writer,
typed full/window consumers and owned `.values` share exact declarations.
Existing direct root/Nullable and Array-chain routes retain their contracts.

The same 62 affected spec files pass 448 examples in each of DEBUG and RELEASE;
the focused DEBUG roster passes 58. Both fresh native captures and separate raw
audits qualify eight profiles and 139 raw process records per mode. Stock reads,
library publication, native ATTACH/CHECK and literal full/middle/zero RowBinary
agree; typed EOF scans retain complete preflight. All 572 generated files match
across modes by actual bytes. An omitted-schedule defect seed fails both late
sibling and nullable-ancestor corruption controls; exact restoration passes.
Each raw audit rejects six CHECK/status-label forgeries and passes after exact
restoration. The auditor's recorder-schema mismatch was corrected before fresh
captures; Count's unchanged argument guard gains an explicit exception effect,
supported by lexical-rescue and LLVM probes, not a proven compiler root cause.

This is recursive leaf reuse plus wrapper state, not all-type/layout coverage.
Variant/runtime Dynamic/JSON/Object QBit products, LC(QBit), QBit aggregate
arguments, Nullable(Array/Map/Nested) and unqualified physical versions retain
guards. Complete shape validation is not unselected-payload authentication;
logical workspace/transport bounds are not RSS or throughput guarantees.
The separately pinned source and runtime differ. Memory/performance remains
deferred, as do general MV/projection execution/writing and broad facade
decomposition. The overall goal remains active. Details:
[RECURSIVE_QBIT_FRONTIER.md](RECURSIVE_QBIT_FRONTIER.md),
[W231 evidence packet](../.landmark/evidence/recursive-qbit-static-w231.json).

Previous recursive QBit Array slice (W230, 2026-10-08): VERIFIED within finite
quiescent Wide/LZ4/Default/plain-mrk2 profiles (scoped verdict: ROBUST).
`Array^n(QBit)` and `Array^n(Nullable(QBit))` reuse existing leaf serde and the
shared static part publisher, typed full/window readers and owned `.values`.
New admission/site, declaration and complete occurrence-schedule owners have
separate files. Array sizes bind child occurrences, including NULL slots;
complete shape checks precede reader publication and EOF callbacks.

The same 54 affected files pass 353 examples in DEBUG and RELEASE; the final
focused DEBUG roster passes 92. Both fresh native runs and separate raw audits
qualify eight profiles and 155 raw process records per mode. Stock reads,
library publication, native ATTACH/CHECK and literal full/middle/empty/EOF
RowBinary agree. All 484 generated files match across modes by actual bytes.
Counting and exact inspection-byte falsifiers exposed and closed per-mark
index replay and an open-time transport-budget reset. Count's retained QBit
argument guard remains closed. Both audits reject coherent CHECK-zero/message
forgeries and pass after exact restoration.

This is reuse of a leaf plus wrapper state, not an all-type/layout claim.
Only Array chains ending in QBit/direct Nullable(QBit) widen; other QBit
container owners retain guards. Logical work limits are not an RSS guarantee.
The pinned source checkout and runtime build are separate; memory/performance
stays deferred. Details: [RECURSIVE_QBIT_FRONTIER.md](RECURSIVE_QBIT_FRONTIER.md),
[W230 evidence packet](../.landmark/evidence/recursive-qbit-w230.json).

Previous offline projection window slice (W229, 2026-10-08): VERIFIED within
finite quiescent Atomic/exact-MergeTree selected-child reading (scoped verdict:
ROBUST). `OfflineTable#scan_projection_typed_window` reuses the existing Wide
child reader; full and window scans share a private single-file admission
owner. Complete resolved-parent child/schema preflight precedes callbacks,
including EOF and children outside the window. Coordinates belong to physical
child rows and marks, while batch identity retains its parent.

The same 37 affected spec files pass 200 examples in DEBUG and RELEASE with
zero failures/errors/pending. Paired native runs and separate raw audits each
qualify six stock-authored JSON/recursive/Dynamic/Count profiles, 30 direct
`mergeTreeProjection` window queries, 60 library window results and 62 native
processes per mode. Count child and parent row axes differ. A first-parent-only
defect seed fails the new controls. A coherent CHECK-message forgery exposed
and closed an auditor-only gap; both final audits reject it and pass after
exact restoration. No base-row fallback, Active/freshness, projection writing,
all-layout or whole-repository claim is made. Details:
[PROJECTION_WINDOW_FRONTIER.md](PROJECTION_WINDOW_FRONTIER.md),
[W229 evidence packet](../.landmark/evidence/projection-window-w229.json).

Previous offline MV metadata slice (W228, 2026-10-08): VERIFIED within the
bounded offline declaration and current-local physical-target identity scope
(scoped adversary verdict: ROBUST). `OfflineTable#materialized_view` exposes
detached target/query/context metadata, and explicit catalog target resolution
checks current physical table identities without reading a view UUID store.
Descriptor/reference/target, target-prefix parsing and query analysis have
separate single-file owners. Full SELECT/WITH text is preserved without widening
the W88 detached-only SELECT-body materializer.

Root hostile probes found and corrected two false-complete inventories: SAMPLE
followed by a second comma relation, and a discarded table-as-string literal
that manufactured an `AS` table reference. Unsupported shapes now return
unknown, a reason and no partial references. Final DEBUG and RELEASE reruns
each pass 187 examples in the same 35 affected catalog/offline/projection spec
files, with no failures, errors or pending. Paired native runs and independent
raw audits each qualify 11 stock-authored views, 26 actual metadata files and
20 raw processes per mode (19 successes plus one expected table-function
refusal). Both audits reject coherent equal-width cross-database target-reference
forgery in both captured helper JSON and raw stdout; exact restoration passes.
Final formatting passed for 10 Crystal files and the 12-file source-hash check
matched frozen inputs; only two Ruby harness fixes changed harness hashes.
Frozen helper SHA-256 values are DEBUG
`c6962ed70ac99ecdd0b91ef2ebd8cf391aab1807f1113d8ddbf1f0d2421588c5` and
RELEASE `105f1d7fe16b50dcbe6328130ae56817816f4580d0b643fdc4ce26a8da2948a2`.
The scoped result does not claim full SQL, all MV/projection behavior, server
activation/freshness, query execution or full-repository coverage.
Details: [MATERIALIZED_VIEW_METADATA_FRONTIER.md](MATERIALIZED_VIEW_METADATA_FRONTIER.md).

Remaining type work must distinguish new leaf serde, physical envelope/layout
state, consumer/admission integration, missing stock-authored qualification
and source-invalid shapes. Existing child codecs already compose recursively;
an unmeasured type/layout product is not automatically an unimplemented codec.
General MV/projection execution/writing, broad facade decomposition and the
full compatibility objective remain open. Memory/performance stays deferred.

Previous AggregateFunction Avg slice (W227, 2026-10-08): VERIFIED within 148
finite quiescent root Wide/LZ4/Default/plain-mrk2 profiles (scoped verdict:
ROBUST). Reader and writer now share an immutable avg-state leaf with promoted
8/16/32-byte numerator and canonical UInt64 VarUInt denominator. Nullable
argument presence and exact Decimal/temporal/LC metadata are preserved.
The new layout owner has its own file; existing static/Variant/Dynamic routes
reuse that leaf rather than adding a serializer per recursive type product.

The same 58 affected spec files pass 346 examples in DEBUG and RELEASE with
no failures, errors or pending examples. Each fresh paired native run qualifies
136 base signatures over 37 source-valid leaf kinds plus 12 metadata witnesses,
13 computed avgState probes and 162 raw processes (160 successes, two expected
Enum construction refusals). Stock reads, library publication, native
ATTACH/CHECK=1, exact full/middle/zero RowBinary, later-mark reads and owned
values pass. Both raw audits reject coherent CHECK-zero and retained-file
forgeries despite green summaries; exact restoration passes. The latter attack
exposed and closed a real auditor-only inventory gap. All 1,776 generated part
files agree across modes by actual bytes, relative path, size and SHA-256.

This qualifies root parts and measured library composition controls, not every
outer native layout/parameter product or aggregate arithmetic. Count, finite
Sum-family and Avg storage are paired; other AggregateFunction states, residual
JSON/Dynamic/Variant/LC/Nested layouts, broader MV/projection inspection and
writing, and large-facade decomposition remain open. Performance is deferred
and the full goal remains active. Details:
[AGGREGATE_FUNCTION_AVG_FRONTIER.md](AGGREGATE_FUNCTION_AVG_FRONTIER.md),
[W227 evidence packet](../.landmark/evidence/aggregate-function-avg-w227.json).

Previous generic AggregateFunction Dynamic slice (W226, 2026-10-08): VERIFIED
within eight finite quiescent Wide/LZ4/Default/plain-mrk2 Dynamic V3/BASIC
profiles (scoped verdict: ROBUST). Existing Count and finite Sum-family leaf
serde now composes through generic Dynamic scalar, ordinary and shared paths.
The missing bulk work was one aggregate data leaf in four logical role and
three physical visitors, not a new serializer per recursive type product.
The default shared-child helper propagates its closed permission through
hidden runtime Dynamic actuals; JSON, borrowed persisted envelopes and the
legacy fixed-union Dynamic API retain their aggregate guards.

The same 55 affected spec files pass 327 examples in DEBUG and RELEASE with
no failures, errors or pending examples. Both paired native runs and separate
raw audits pass eight profiles and 171 successful process records per mode:
stock reads, library part publication, native ATTACH/CHECK=1 and exact
full/middle/zero RowBinary plus known/shared placement. Coherent successful-exit
CHECK-zero seeds reject despite green summaries; exact restoration returns
both audits to green. All 156 generated part files match across modes by
path, size and SHA-256; this is not a substitute for literal native reads.
DEBUG evidence predates whitespace-only helper/consumer-spec formatting;
production bytes are unchanged and RELEASE uses the final formatted sources.

Local implementation commit: `0402a6bbfd8512105589acb8b1500a75780dbadc`.
No all-product/all-layout, whole-catalog/projection-native, aggregate execution,
MV/projection writing or performance claim is made. The full goal remains
active and performance work remains deferred. Details:
[AGGREGATE_FUNCTION_DYNAMIC_FRONTIER.md](AGGREGATE_FUNCTION_DYNAMIC_FRONTIER.md),
[W226 evidence packet](../.landmark/evidence/aggregate-function-dynamic-w226.json).

Previous recursive AggregateFunction Variant slice (W225, 2026-10-08): VERIFIED
within seven finite profiles (scoped verdict: ROBUST). The shared contextual
admission visitor now traverses AggregateFunction-bearing Variant alternatives.
Normal and wire constructors admit those shapes; generic values and bulk routes
reuse existing Count/Sum leaf codecs, recursive roles, paired publication,
readers, typed callbacks/windows and owned `.values`. The fixed legacy Variant
unions were not widened. Count retains VarUInt state; Sum remains a nominal
opaque state lane and its argument is descriptor metadata.

The same unique 76-file affected roster passes 433 examples with zero
failures/errors/pending in both DEBUG and RELEASE. RELEASE used eleven serial
cohorts with counts `32,30,25,52,43,45,36,23,37,59,51`. Final format checking
covers eight affected Crystal files, and the final source-freeze check covers
all 1,311 entries. Fresh native helpers in both modes qualify seven stock reads
and seven library ATTACH/CHECK/exact full, middle and empty RowBinary witnesses;
each mode records 136 `success_exit0` raw process records. Both separate final
raw audits pass. DEBUG helper SHA-256 is
`bd5165752d7dbece307fff28bd934a4513c9e4eca6db7e1d0e28423cfa448933`; RELEASE
helper SHA-256 is `6495e8397c56a8eb8304705e61004c91b9ad4e7e26f1b73dc3d64bd58cccdec8`.

CHECK-zero and terminal-literal controls pass in both modes with exact
restoration and no generated-file changes. A separately executed scratch
reference/hash/count comparison finds all 130 generated files agree across the
seven profiles and with attached records; that inventory check is not
behavioral proof. The auditor-only sorted-key fix followed DEBUG native
qualification; the untouched raw evidence tree was separately re-audited.
Source characterization/instrumentation developed alongside production after
descriptor RED, and the pinned source/runtime are different builds.

The scope is quiescent Wide/LZ4/Default/plain-mrk2, BASIC discriminator, five
parent rows and marks `[2,2,1]` plus terminal zero. Only root Variant has both
String profiles; wrapped profiles use SingleStream. Synthetic offline catalogs
and unit-level projection-child tests are not native full-catalog or native
projection integration. Direct Nullable(AF) and LC(AF) remain rejected.
Dynamic/JSON AF envelopes, other AF families/layouts, MV/projection
writing/semantics, broad facade cleanup and performance remain outside this
qualification; the exact inherited 64 MiB callback boundary was not measured
with a large W225 fixture. No full-type compatibility is claimed.
The full storage goal remains active; performance work stays deferred.
Details: [AGGREGATE_FUNCTION_VARIANT_FRONTIER.md](AGGREGATE_FUNCTION_VARIANT_FRONTIER.md),
[W225 evidence packet](../.landmark/evidence/aggregate-function-variant-w225.json).

Previous recursive AggregateFunction storage slice (W224, 2026-10-08): VERIFIED
within the nine measured static profiles (scoped verdict: ROBUST). Array,
named/unnamed Tuple, Map values, nominal Nested and eligible Nullable(Tuple)
reuse existing child codecs and physical schedules around Count/W223 Sum
states. One contextual admission owner replaces root-only guards; aggregate
arguments remain descriptor metadata, not child row domains. Root Count keeps
exact nominal dispatch. Shared readers/writers, typed batches, owned column
`.values` and ordinary offline typed callbacks/windows reuse existing owners.
The new private Frame has its own file; broad legacy facade cleanup stays open.

The 69-file affected roster passes 382 examples per DEBUG/RELEASE mode. After
behavior-neutral file extraction/formatting and a diagnostic-only change,
the final seven-file focused/Count-control roster passes 39 examples per mode.
All runs have zero failures/errors/pending; this is explicit composed lineage,
not a whole-suite rerun at the final file layout. Fresh final-layout native
helpers qualify nine stock reads and nine library ATTACH/CHECK/exact-value
witnesses per mode. Both separate raw audits pass 177 process records (175
successes plus two expected type refusals). Executed raw CHECK-result-zero
seeds reject despite green summaries, and exact restoration returns to green.
All 146 generated file inventories agree across modes.

The finite profile is quiescent Wide/LZ4/Default/plain-mrk2, five rows and real
marks [2,2,1] plus terminal zero. Nested is exact nominal on this runtime.
Map aggregate keys remain a library guard despite observed stock constructor
acceptance. At the W224 closure, aggregate-bearing LC/Variant/Dynamic/JSON
envelopes, other state families, remaining physical layouts, native MV/
projection writing/semantics and broad facade decomposition remained open.
Stock public native checks use
WidePartTable; offline `.values` uses synthetic library-part catalogs, and
W224 projection-child controls are unit-level, not new native offline coverage.
Memory/performance remains deferred; the full goal stays active. Details:
[AGGREGATE_FUNCTION_RECURSIVE_STORAGE_FRONTIER.md](AGGREGATE_FUNCTION_RECURSIVE_STORAGE_FRONTIER.md),
[W224 evidence packet](../.landmark/evidence/aggregate-function-recursive-w224.json).

Previous AggregateFunction Sum-family slice (W223, 2026-10-08): VERIFIED within
the finite root-column scope (scoped verdict: ROBUST). Shared tag `0x25` now
has an immutable generic descriptor and separate state admission/plan/codec
owners; Count retains exact nominal dispatch and its existing VarUInt wire.
Root sum, sumWithOverflow and sumKahan states preserve accumulator bytes,
Nullable presence and declared LC metadata without treating argument metadata
as stored value children. Shared bulk publication, generic typed batches and
owned offline column `.values` reuse existing owners. Each new production
class has its own file; broad legacy facade decomposition remains open.

The same 55 affected spec files pass 291 examples in each DEBUG/RELEASE, zero
failures/errors/pending. Fresh native runs per mode pass 43 stock reads and
43 library ATTACH/CHECK/exact-state witnesses, plus 78 stock construction cases.
Both raw audits pass all 984 process records per mode. Executed inconsistent
status and coherent CHECK-result-zero seeds reject despite green summaries;
exact restoration returns the audit to green. Tooling profile/record defects
were corrected without relaxing production admission or physical guards.

This qualifies finite Wide/LZ4/Default/plain-mrk2 root columns, five rows and
real marks [2,2,1], not arbitrary wrapper products or aggregate execution.
At the W223 closure, ordinary OfflineTable.scan_typed/window Sum callbacks, outer aggregate-state
composition, other AggregateFunction families, remaining JSON/Dynamic/Variant/
LC/Nested physical profiles, native MV/projection writing/semantics and broader
facade cleanup remain open. Memory/performance remains deferred; the full goal
stays active. Details:
[AGGREGATE_FUNCTION_SUM_FRONTIER.md](AGGREGATE_FUNCTION_SUM_FRONTIER.md),
[W223 evidence packet](../.landmark/evidence/aggregate-function-sum-w223.json).

Current recursive SimpleAggregateFunction slice (W222, 2026-10-08): VERIFIED
within the finite root-SAF-column scope (scoped verdict: ROBUST). Existing
Array/Tuple/Map/Nullable child codecs compose eligible SAF storage without a
serializer per product. Eight additional canonical identities and bounded
positive UInt64 function parameters bring descriptor coverage to nineteen
canonical identities; the pinned source has twenty-two factory spellings,
including three mapped-array aliases. Canonical identity, result/storage
equality and physical-profile admission remain separate responsibilities.
The neutral recursive grammar, SAF admission and parameter owners each have
their own file. Count shares syntax, not the broadened SAF policy; legacy
scalar APIs retain their narrower contracts.

The same 49 affected spec files pass 261 examples in each of DEBUG/RELEASE,
zero failures/errors/pending. Fresh native runs per mode pass 39 stock reads,
39 library ATTACH/CHECK/literal-value witnesses and public batch/owned-values
checks. Both raw audits pass with external helper pins; all 626 generated file
inventories agree across modes. A failed-process sidecar is rejected despite
unchanged green summaries; exact restoration returns the audit to green.
Test-infrastructure contract defects were corrected without relaxing production
guards. The finite profile is Wide/LZ4/plain-mrk2 with the measured String modes,
five rows and real mark grid [2,2,1]. Arbitrary products, generic nested-SAF
physical qualification, LC/JSON/Dynamic/Variant children, remaining layouts,
non-Count states, MV/projection semantics/writing and broader facade cleanup
remain open. Memory/performance stays deferred; the full goal stays active.
Details: [SIMPLE_AGGREGATE_RECURSIVE_STORAGE_FRONTIER.md](SIMPLE_AGGREGATE_RECURSIVE_STORAGE_FRONTIER.md),
[W222 evidence packet](../.landmark/evidence/simple-aggregate-recursive-w222.json).

Current nullable-storage SimpleAggregateFunction slice (W221, 2026-10-08):
VERIFIED within the finite declared scope (scoped verdict: ROBUST). Existing
child codecs now compose `any_respect_nulls`, `anyLast_respect_nulls` and one
inner Nullable storage child under the measured function/result-type law.
Inner and outer Nullable remain distinct nominal declarations; double
nullability is refused. Shared static bulk reader/writer/publication owners
have their own files, with thin SAF/Nested nominal adapters. Public borrowed
batches and owned `.values` use the shared recursive value/budget path;
legacy scalar accessors retain their narrower semantics.

The same 30 affected spec files pass 182 examples in each of DEBUG/RELEASE,
zero failures/errors/pending. Fresh native runs per mode pass 186 stock part
reads and 186 library ATTACH/CHECK/literal-value witnesses. Both raw matrices
pass a separately executed audit with external runtime/helper hashes. All
2,496 generated file inventories agree across modes. Executed nominal/payload
stage substitutions reject and preserve unrelated files; an inconsistent
process-sidecar seed rejects despite a green summary, and exact restoration
returns the audit to green. The combined RELEASE compiler was terminated
before tests near its memory ceiling; replacement serial groups pass the
same exact roster. No production admission guard was relaxed for corrected
String-profile, substream-order or source-backed ATTACH auxiliary-file oracles.

This is recursive codec/context composition, not one serializer per product
or all-layout compatibility. Finite witnesses cover Wide/LZ4/plain-mrk2, 29
leaf/parameter witnesses, three legal nominal shapes, both String profiles
and six old-function controls. Production assumes quiescent parts and checks
declared sizes, not complete payload hashes. Logical ownership accounting
is not peak RSS. Public multi-part/projection controls are synthetic, not a
native full-catalog discovery certificate. At W221 SAF had eleven canonical
identities; the source's twenty-two allowlist spellings are not twenty-two
distinct canonical identities (see W222 above). At that closure, other products,
non-Count states, physical layouts, MV/projection writing/semantics and broad
facade decomposition stay open. Memory/performance remains deferred; the
full goal stays active. Details:
[SIMPLE_AGGREGATE_NULLABLE_FRONTIER.md](SIMPLE_AGGREGATE_NULLABLE_FRONTIER.md),
[W221 evidence packet](../.landmark/evidence/simple-aggregate-nullable-w221.json).

Current owned Dynamic consumer slice (W220, 2026-10-08): VERIFIED within the
finite declared scope (scoped verdict: ROBUST). Public column `.values`
materializes the existing generic Dynamic-bearing grammar as detached
immutable `BinaryValue` roots. One private materializer composes existing
physical readers and recursive budget visitors; no per-product codec, new
writer profile or public return union is introduced. Exact bare `Dynamic`
retains its legacy route. Cumulative retained-owner limits cross marks/parts;
known logical workspace includes the actual retained mark grids, not a
complete transient-decoded-owner or peak-RSS bound.

The focused gate passes 10 examples and seven regression cohorts pass 271
examples (40 unique files) in each of DEBUG/RELEASE, with zero failures/errors/
pending. Fresh native runs per mode pass 34 stock-authored source part reads
through public `OfflineTable[column].values` and the existing 34 library
direct ATTACH/CHECK witnesses. Both raw matrices pass a separately executed
audit with externally measured helper artifact pins. Eight actual clean
controls pass and 66 semantic/identity mutants are rejected. The audit checks
reported signatures; exact recursive fixture equality is asserted inside the
pinned Crystal helper. Native catalog discovery and library-side `.values`
are not qualified by these witnesses. The unrelated legacy range-error/budget
regression was reproduced on a clean baseline and repaired separately in
`551642a07d3284122d8b0e50d4a16a9f84929c10`.

The full types/MV/projection goal remains active. Residual physical profiles,
aggregate states beyond Count, broader SimpleAggregateFunction admission,
MV/projection writing/semantics and facade decomposition remain open;
memory/performance stays deferred. Details:
[DYNAMIC_OWNED_VALUES_FRONTIER.md](DYNAMIC_OWNED_VALUES_FRONTIER.md),
[W220 evidence packet](../.landmark/evidence/dynamic-owned-values-w220.json).

Current specialized projection-reader slice (W217/W218/W219, 2026-10-08):
VERIFIED within the finite declared scope (scoped verdict: ROBUST).
Selected Wide projection children reuse existing Object, Array(JSON),
recursive JSON, Dynamic bulk and exact Count owners. The two real stock
context gaps discovered during qualification are closed: ordered Default
Tuple serializer metadata has a bounded schema-bound owner in its own file;
Count and ordinary UInt64 expression columns bind canonical escaped physical
names through admission, primary selection and mark-range reads.

The same 48 affected spec files pass 252 examples in DEBUG and 252 in RELEASE
(26 focused plus five regression cohorts). Fresh native runs pass all six
original families per mode through low-level and OfflineTable projection
consumers, with exact literal stock/library values and successful stock
CHECKs. Grouped Count has three child rows/[2,1] versus six parent rows/[2,2,2].
The separate read-only audit passes both raw evidence trees, exact source
hashes and complete unchanged physical inputs. Actual parent-path and Tuple
validator-bypass seeds discriminate defects and are restored. A missed raw
UInt64 mark-range lookup and historical unsafe-filename error precedence were
also caught by executed tests and corrected without changing their assertions.

This is recursive owner/context composition, not a codec per type product or
all-layout compatibility. Writer profiles are unchanged. At that closure,
owned generic Dynamic offline values remained open (now covered by W220's
finite consumer slice above). Other JSON/shared layouts and wrapper admission gaps,
MV SQL execution, projection writing/optimizer/freshness/provenance and broad
facade decomposition remain open. Memory/performance work stays deferred; no
benchmark, RSS, production checksum-hash or whole-scan callback-atomicity claim
is made. Details:
[PROJECTION_SPECIALIZED_READERS_FRONTIER.md](PROJECTION_SPECIALIZED_READERS_FRONTIER.md),
[RECURSIVE_TUPLE_METADATA_FRONTIER.md](RECURSIVE_TUPLE_METADATA_FRONTIER.md),
[AGGREGATE_COUNT_PHYSICAL_NAMES_FRONTIER.md](AGGREGATE_COUNT_PHYSICAL_NAMES_FRONTIER.md),
[W217 evidence packet](../.landmark/evidence/specialized-projection-readers-w217.json).

Current Object composition slice (W216, 2026-10-07): bound ordinary JSON
actual leaves at inferred Object Dynamic paths are VERIFIED within a finite
scope (scoped verdict: ROBUST). The existing recursive visitor and child
Object serializer now share an exact root-path/arm/leaf binding roster with
complete-part writers, automatic metadata readers and column/table consumers.
No codec is added per wrapper product. Physical P, logical Q, whole-arm
identity and absolute typed/inferred origins remain separate and checked.

The same 152 affected spec files pass 914 examples in each of DEBUG and
RELEASE, in 19 serial cohorts per mode; the five-file W215/W216 focused gates
pass 34 examples per mode. Fresh native qualification passes four cells per
mode (two String profiles x BASIC/COMPACT Dynamic discriminators, not Compact
parts): four stock reads and four library direct ATTACHes with CHECKs. Stock
and library use identical finite declarations. Independent raw input, SQL,
result and manifest audits pass; all 228 generated part files reconcile
across modes. Actual origin-reset and whole-arm-seal falsifiers discriminate
the attacked defects; the original W215 depth regression remains guarded.

This closes one recursive handoff, not every type/layout product. Outer Object
shared MAP/Copy and advanced layouts/profiles, generic Dynamic owned offline
values, MV/projection propagation and broad facade decomposition remain open.
Memory/performance work remains deferred; the overall goal stays active.
No benchmark, RSS, production checksum-hash or whole-scan callback-atomicity
claim is made. Details:
[OBJECT_RECURSIVE_DYNAMIC_FRONTIER.md](OBJECT_RECURSIVE_DYNAMIC_FRONTIER.md),
[W216 evidence packet](../.landmark/evidence/object-inferred-dynamic-json-w216.json).

Previous Object composition slice (W215, 2026-10-07): ordinary JSON actual
leaves at declared Object typed-Dynamic sites are VERIFIED within the finite
scope below (scoped verdict: ROBUST). Exact persisted child bindings reuse the
generic recursive visitor and existing Object child serializer;
`ObjectDocumentTypedDynamicJsonPhysical` composes child physical pairs in one
owner. Parent physical P, logical child Q and inherited descriptor depth stay
distinct. Ordinary no-JSON selected reads retain their prior path; no codec
per wrapper product was added.

The same 150 unique spec files pass 898 examples in each of DEBUG and RELEASE,
partitioned into 18 serial cohorts per mode; the final focused gates pass 18
examples in each mode. Corrected-state native qualification passes four cells
per mode (single/with-size String profiles x BASIC/COMPACT Dynamic
discriminators; not the Compact part layout): four stock reads and four
generated direct ATTACHes, with source and attached source/library CHECKs.
The root raw-artifact audit exits zero; all 188 generated library-part files
reconcile across modes. Stock fixtures are intentionally asymmetric with the
library output, so this is not an equivalent-descriptor claim. The empty
advanced Object `max_depth=1` regression and depth-origin reset falsifiers were
also caught and corrected/guarded within this slice.

The W215 evidence is scoped to declared typed-Dynamic JSON leaves and the
recorded fixtures. At that closure, root-inferred Object paths, outer shared
MAP/Copy, other layouts, owned offline values and MV/projection propagation
remained open; no all-type,
whole-scan callback-atomicity, checksum-hash, benchmark or RSS claim is made.
Broad facade decomposition remains open and the overall goal stays active.
Details: [OBJECT_RECURSIVE_DYNAMIC_FRONTIER.md](OBJECT_RECURSIVE_DYNAMIC_FRONTIER.md),
[W215 evidence packet](../.landmark/evidence/object-typed-dynamic-json-w215.json).

Previous finite shared-envelope component (W213, 2026-10-07): generic Dynamic
bulk/physical/table readers and writers reuse existing scalar recursion for
SharedVariant inline JSON-bearing actuals. Only two current production call
sites opt in; default helper, borrowed, legacy Dynamic and Object shared
MAP/Copy guards remain closed. Ordinary W212 JSON leaves keep exact Object
bindings. No product-specific serializer or public facade was added.

The same 86 affected files pass 528 examples in DEBUG and 528 in RELEASE.
Four production defect seeds fail assertions and restore exactly; a changed
native expected-value seed fails after a successful stock process. Fresh
four-family/two-profile matrices read eight stock parts and directly
ATTACH/CHECK eight library parts per mode. All 140 library-part files agree
across modes. Root audits raw process/input/executable identities. Scoped
verdict: ROBUST, not all combinations/layouts, checksum hashes, RSS or performance.

At W213 closure, the next work was Object path Dynamic JSON bindings, owned
offline values and projection/MV consumer propagation. JSON SKIP/SKIP REGEXP,
other layouts, inherited owner-accounting gaps and broad class decomposition
remain open. Performance stays deferred; the overall goal remains active. Details:
[DYNAMIC_SHARED_JSON_FRONTIER.md](DYNAMIC_SHARED_JSON_FRONTIER.md),
`.landmark/evidence/dynamic-shared-json-w213.json`.

Previous finite recursive-composition component (W212, 2026-10-07): ordinary
Dynamic actuals can contain bound JSON leaves through the existing wrapper
walker and Object serializer. Array/Tuple/Map/Nullable/Variant composition
retains exact descriptor-child identity, P/Q/R/E occurrence domains, physical
names, inherited budgets and all unused/empty child schedules. Complete-part
writing, automatic reading and the W211 typed-table route share this handoff;
there is no serializer per product of types. Two cohesive new owners have their
own source files: immutable leaf identity and the complete-domain census.

The same 62 affected files pass 388 examples per mode; final focused gates pass
17 per mode. Four production seeds and one native-oracle seed fail their
unchanged checks before exact restoration. Fresh six-family/two-profile native
matrices read stock parts and directly ATTACH/CHECK 12 library parts per mode;
all 874 library-part files agree across DEBUG/RELEASE. Root audits raw process
records, immutable inputs and executable lineage. Scoped verdict: ROBUST, not
all wrapper products/layouts, checksum hashes, lazy-read cost or RSS.

Next: SharedVariant inline JSON, Object path Dynamic JSON bindings, owned
offline values and projection/MV consumer propagation. JSON SKIP/SKIP REGEXP,
other layouts, inherited owner-accounting gaps and broad class decomposition
remain open. Performance stays deferred; the overall goal remains active.
Details: [DYNAMIC_JSON_RECURSIVE_FRONTIER.md](DYNAMIC_JSON_RECURSIVE_FRONTIER.md),
`.landmark/evidence/dynamic-json-recursive-w212.json`.

Previous finite table-consumer component (W211, 2026-10-07): typed table batches
now expose existing Dynamic bulk storage via
`WidePartTableBatch#dynamic_bulk_values_for(column) : Slice(BinaryValue)`.
Root/Array/Tuple/root-Nested carriers and admitted nested actual Dynamic trees
reuse the same reader. Canonical declaration identity, complete parent/child
schedules (including empty selections), and cumulative per-mark logical
ownership are checked before exposing the offending mark. Bare legacy Dynamic
and nominal-JSON accessors retain their contracts. No leaf codec or physical
layout admission is added.

Two cohesive declaration/table adapter owners have separate files. The same
79 affected files pass 374 examples in DEBUG and 374 in RELEASE; final focused
gates pass 13 per mode. Three deliberate defects fail unchanged assertions
before exact restoration. Fresh W203/W210 probes exercise the new consumer on
stock parts and directly ATTACH/CHECK 14 library parts per mode; all 510 part
files agree across DEBUG/RELEASE. Root audits raw invocations and input lineage.
Scoped verdict: ROBUST for this finite component, not all type/layout products,
lazy-read cost, transient RSS, checksum hashes or whole-scan callback atomicity.

Next: remaining contextual composition edges (wrapped JSON actuals,
SharedVariant inline JSON and Object path Dynamic children needing bindings),
owned offline-column values and projection/MV consumer propagation. Other
layouts/types, JSON SKIP/SKIP REGEXP, inherited owner-accounting gaps and broad
class decomposition remain open. Performance is deferred; the overall goal
remains active. Details: [DYNAMIC_TABLE_CONSUMER_FRONTIER.md](DYNAMIC_TABLE_CONSUMER_FRONTIER.md),
`.landmark/evidence/dynamic-table-consumer-w211.json`.

Previous finite physical/public component (W210, 2026-10-07): direct ordinary
Dynamic JSON arms reuse the existing Object physical owner, including unused
bound arms. Complete-part writers accept explicit child bindings; readers
recover bindings from persisted parent/child metadata. Root Dynamic and
Array(Dynamic) have fresh stock-authored/read and library-authored ATTACH/CHECK
witnesses in both String profiles, in DEBUG and RELEASE. Recursive carriers
and the existing nominal-JSON table dispatch route pass focused tests too;
this does not qualify a generic root-Dynamic table batch accessor.

The physical handoff preserves parent P, Dynamic occurrences Q and selected
JSON occurrences R independently. Child marks retain P even when Q or R is
zero. Object shared MAP uses default single-stream String serde while ordinary
typed/Dynamic children inherit the parent profile, matching the pinned source.
Leaf codecs are composed, not duplicated per product of types. Two new physical
site/coordinate owners each have their own file; repository-wide decomposition
is still open.

The same 188-file affected corpus passes 1179 examples per mode: one DEBUG run
and four disjoint RELEASE groups under the unchanged memory cap. Final focused
gates pass 11 per mode. Paired native probes directly ATTACH four library parts
per mode; all 264 generated part files agree across DEBUG/RELEASE. Independent
literal roster assertions exposed and fixed a matching writer/reader profile
mistake. Hostile seeds discriminate positive-but-wrong P, omitted empty-table
validation and both staged JSON-content comparisons before exact restoration.
Scoped verdict: ROBUST for this finite composition, not all CH type/layout
products, lazy-read cost, whole-file checksum verification or fault atomicity.

Next: the generic Dynamic table consumer and remaining contextual composition
edges (wrapped JSON actuals, SharedVariant inline JSON and Object path Dynamic
children needing bindings). JSON SKIP/SKIP REGEXP, additional physical layouts,
inherited owner-accounting gaps, MV/projections and broad class decomposition
remain open. Performance stays deferred and the overall goal remains active.
Details: [DYNAMIC_JSON_PHYSICAL_COMPOSITION_FRONTIER.md](DYNAMIC_JSON_PHYSICAL_COMPOSITION_FRONTIER.md),
`.landmark/evidence/dynamic-json-physical-w210.json`.

Previous finite normalized component (W209, 2026-10-07): explicit ordinary
Dynamic JSON actuals now compose with the existing Object child-site codec in
BinaryDynamicBulk streams. The generic recursive traversal collects/injects
JSON rows through the W208 adapter; two separate writer/reader classes own the
handoff. This reuses leaf/Object serde, not one serializer per type product.
Bindings cover all contextual direct JSON arms, including unused arms.

The complete normalized discriminator census precedes Object child decode;
Object grids retain physical parent P and selected JSON R, not Dynamic-site Q.
All children and all parent marks are decoded before returning a window,
including an empty selection. The finite path is eager, not a lazy-read or
selected-window cost guarantee. Complete actual/path rosters, typed Nullable
NULL, shared budget identity and inherited unused-actual depth are checked.
Nominal JSON-containing Bulk descriptors and unbound lower owners remain
guarded. Physical/public storage admission does not widen.

The same 187 affected files pass 1168 DEBUG and 1168 RELEASE examples; final
focused gates pass 14 per mode, all with zero failures/errors/pending and
actual guarded exit 0. Four final defect seeds reject under the unchanged
focused spec before exact restoration: lost budget identity, premature empty
return, omitted unused-roster identity and typed-depth off-by-one. The depth
seed gives an executed error, not an assertion failure. Root independently
checked the literals, owner/admission boundaries, seeds and guarded results.
Scoped verdict: ROBUST for the normalized component and executed corpus.

A fresh clean shallow ClickHouse reference is pinned to
`0ca8150d9b1d0886edb2e3b4ab65eebb768d0357` (2026-10-07). It is not the stock
runtime build pin, and W209 runs no native interoperability workloads.
Next: physical/public part/column/table propagation and fresh bidirectional
stock Dynamic(JSON) witnesses, CHECK and direct ATTACH. Full types/layouts,
MV/projections, broader owner-accounting gaps and repository-wide decomposition
remain open. Performance stays deferred; the overall goal is active.
Details: [DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md](DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md),
`.landmark/evidence/dynamic-json-bulk-object-w209.json`.

Previous finite logical component (W208, 2026-10-07): an ordinary Dynamic JSON arm
can bind its exact contextual site/canonical index and descriptor to an existing
Object plan. The Object schema comes directly from JSON caps and typed paths,
without rendering/reparsing the descriptor. `BinaryJsonObjectAdapter` borrows
immutable child values in both directions and preserves typed Nullable NULL;
only untyped Nothing NULL is omitted. Each new owner has its own source file.

Borrowed-budget/depth entry points in BinaryJsonRow and ObjectDocumentSchema
keep sibling work cumulative. Typed value descriptors that are equal but owned
by a separate graph are bounded before structural equality; the shared-root
literal is 14 nodes/12 edges, the distinct-root literal 20/16. The old W181 exact
fixture was corrected to account for those distinct graphs, not made unbounded.
Logical work/path-copy bytes are not retained heap or RSS measurements.

The same 186 affected files pass 1154 DEBUG and 1154 RELEASE examples; focused
final gates pass 18 per mode, all with zero failures/errors/pending and actual
guarded exit 0. Four defect seeds reject before exact restoration: wrong site,
missing source owner, dropped typed NULL, and skipped distinct descriptor
preflight. The NULL seed raises an executed error, not an assertion failure.
Root independently checked the literals, owner graph, seeds and guarded results.
Scoped verdict: ROBUST for the logical component and executed profiles.

This is not persisted Dynamic(JSON) admission. Rows carry no enclosing-site
provenance: consumers must select the exact binding and validate its contextual
roster; W208 adds no physical consumer enforcing that obligation. Object codecs
remain the physical admission authority, and existing JSON storage guards stay
closed. At that checkpoint the BinaryBulk ordinary-arm handoff, full P/Q/R
census, public column/table propagation and fresh bidirectional stock
interoperability were the next frontier. W209 now qualifies the normalized
handoff/census only, not physical/public storage interoperability.
Full types/layouts, MV/projections, broader owner-accounting gaps and repository-
wide decomposition remain open. Performance stays deferred; the goal is active.
Details: [DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md](DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md),
`.landmark/evidence/dynamic-json-object-bridge-w208.json`.

Previous finite prerequisite (W207, 2026-10-07): the shared materialization budget
now traverses retained BinaryJsonRow entries and BinaryJsonType typed rosters.
Path Strings are metadata, child values/types inherit depth, and counter
admission remains atomic. Equal-but-distinct row/value descriptor roots are
both charged; a shared root is not counted twice for that JSON edge. This is
logical occurrence accounting, not unique-allocation or RSS accounting.

The same 185 affected files pass 1145 DEBUG and 1145 RELEASE examples; focused
final gates pass nine per mode, all with zero failures/errors/pending and
actual guarded exit 0. Three seeded final defects cause eight, five and one
unchanged-test failures before exact restoration. Root's ownership review
found the distinct-root counterexample after the initial green snapshot; its
ninth test first measured 1354 rather than the independent 1927 logical bytes.
Scoped verdict: ROBUST for the JSON-owner extension and executed profiles.
Inherited Interval/SimpleAggregate sidecar accounting, AggregateCount metadata
outside JSON and the broader QBitValue audit remain open; this is not a
complete generic-owner budget guarantee or new persisted type admission.

At that checkpoint, ordinary Dynamic JSON-arm binding to Object storage was the
next proposed capability; W208 qualifies only its logical component. Full
types/layouts, MV/projections and repository-wide decomposition
remain open; performance is deferred and the overall goal remains active.
Details: [DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md](DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md),
`.landmark/evidence/dynamic-json-materialization-w207.json`.

Previous finite compatibility frontier (W206 checkpoint A, 2026-10-07): direct
JSON actual descriptors are representable through the existing Dynamic V3
full/prefix/paired metadata owner. This is metadata only. Bare Dynamic values
and root Object plans explicitly reject unbound JSON, including unused arms;
wrapped/physical/bulk/typed Object/SharedVariant guards remain. Scalar RowBinary
Dynamic(JSON) is preserved. No per-product leaf serializer was introduced.

The same 184 affected files pass 1136 DEBUG and 1136 RELEASE examples; focused
gates pass 22 per mode, all with zero failures/errors/pending and actual guarded
exit 0. Disabling both new guards causes three unchanged-test failures before
exact restoration. Each final native mode checks one fresh nonempty stock part,
one CHECK, eight independent value/type/shared-state observations and the exact
23-byte metadata literal (statistics offset 19, counts [8,0]). All 27 source
files remain unchanged per mode; part bytes and helper reports agree. Twelve
semantic oracle mutations and a helper-provenance regression are covered.
Root independently audits raw process/SQL/file evidence. Scoped verdict: ROBUST
for metadata only; no JSON-arm value handoff, library part or ATTACH is claimed.

The next active capability is an exact ordinary Dynamic JSON-arm binding to
the existing Object owner, preserving physical P, site Q and selected-arm R
domains and cumulative budgets. Full types, wider layouts/dictionary schedules,
MV/projections and repository-wide class decomposition remain open. Performance
is deferred and the overall goal remains active. Details:
[DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md](DYNAMIC_JSON_OBJECT_HANDOFF_FRONTIER.md),
`.landmark/evidence/dynamic-json-metadata-w206.json`.

Previous finite compatibility frontier (W205, 2026-10-07): whole-part positive
parent P with child Q=0 is now qualified for the existing recursive
Array(Tuple(JSON, Dynamic)) public column/table and complete-part APIs. No
production code or type admission changed. Both String profiles pass fresh
stock-to-library and library-to-stock gates in DEBUG and RELEASE. Stock's
independently empty actual/path roster and the library's unused UInt64 actual
are retained rather than normalized.

The same 182 affected files pass 1125 DEBUG and 1125 RELEASE examples; focused
DEBUG passes 22, all with zero failures/errors/pending and actual guarded exits
0. Per native mode: two direct ATTACHes, six CHECKs, 96 selected-row observations
across repeated windows and 122 unchanged published files. All 62 generated
files and normalized helper reports agree across modes. Nine instrument/oracle
mutations reject per mode. A separate checksum-resealed persisted Array-size
contradiction rejects before a table callback through Dynamic LC census; that
unused LC(String) actual case remains library-only. Scoped verdict: ROBUST.

The next proposed capability at that checkpoint was a direct JSON Dynamic
actual bound to the existing Object owner, reusing the ordinary roster/statistics
owner rather than adding a serializer per product. W206 admits its metadata,
not its value-ready Object handoff. Wider layouts and dictionary schedules,
arbitrary publication/catalog dispatch, full types and
MV/projections, and repository-wide class decomposition remain open.
Performance stays deferred and the overall goal remains active. Details:
[RECURSIVE_ZERO_OCCURRENCE_FRONTIER.md](RECURSIVE_ZERO_OCCURRENCE_FRONTIER.md),
`.landmark/evidence/recursive-zero-occurrence-w205.json`.

Previous finite recursive public-part frontier (W204, 2026-10-07): the existing
Array/Tuple JSON reader, typed table consumer and complete-part writer compose
JSON-free Dynamic-bearing siblings through the shared generic codecs. The
writer takes explicit prepared Dynamic site plans; the reader discovers actual
rosters parent-first and reuses bound physical owners. Physical parent P marks
and child occurrence Q schedules remain distinct, including zero-Q marks.
Inherited Array names, descriptor depth, LC replay and cumulative budgets are
preserved. `DynamicBulkSiteReader` and the descriptor-preflight receipt have
their own files; the standalone Dynamic column facade delegates to the same
site owner. No serializer per Cartesian type product was added.

The same 180 affected files pass 1121 DEBUG and 1121 RELEASE examples; the
focused gate passes 18. All have no failures/errors/pending. Four mixed carriers
under two String profiles pass fresh stock-to-library and library-to-stock
native gates in both modes: eight direct ATTACHes, 24 CHECKs and 384 independent
selected literal/type/state observations per mode. Thirteen oracle mutations
are rejected per mode; a seeded production P/Q defect breaks both positives
before restoration. All 364 generated files and normalized helper reports
match across modes. Scoped verdict: ROBUST.

At the W204 frontier, whole-part all-zero-Q had library-only tests, not a
separate stock witness; W205 qualifies that finite missing native case.
JSON-as-Dynamic-actual, additional wrapper/layout contracts, broader dictionary
schedules, general publication/catalog dispatch, full MV/projections and
repository-wide decomposition remain open. Performance is still deferred and
the overall goal is not complete. Details:
[RECURSIVE_DYNAMIC_JSON_STORAGE_FRONTIER.md](RECURSIVE_DYNAMIC_JSON_STORAGE_FRONTIER.md),
`.landmark/evidence/recursive-dynamic-json-storage-w204.json`.

Previous finite public-part frontier (W203, 2026-10-07): a generic direct
Dynamic-bearing complete-part reader/writer reuses the recursive BinaryBulk
owners. `write_uint64_dynamic_bulk_part` accepts an explicit per-site structure
map; `DynamicBulkColumnReader` discovers persisted sites parent-first, including
sites revealed by an outer actual roster. The existing static Nested API and
the new Dynamic API share one two-column publication workflow. Column, input,
physical site-name and Tuple metadata responsibilities have separate classes.

The same exact 177 affected files pass 1112 DEBUG and 1112 RELEASE examples;
final focused and post-seed restoration gates pass 27 examples. All successful
gates have zero failures/errors/pending and guarded actual exits 0. Fresh native
captures qualify root Dynamic, Array(Dynamic), Tuple(Dynamic, String), nominal
Nested with LC/Variant/Dynamic/String, and a Dynamic actual Tuple revealing an
inner site, under both String profiles and in both directions. Per mode: ten
direct library ATTACHes, thirty CHECKs, 480 selected literal/type/shared-state
observations across overlapping windows, and 504 unchanged published files.
DEBUG/RELEASE generated bytes and normalized reports agree. A seeded wrong LC
selection offset causes one unchanged-test failure; 49 raw/helper/report
mutations per mode are rejected. Scoped verdict: ROBUST.

No leaf serializer per Cartesian product was introduced. Root Tuple metadata
is now recursively schema-validated on an explicit opt-in seam; a present entry
without `subcolumns` is rejected, an omitted entry uses Default, and the old
Object parser stays strict. Generic descriptor composition is distinct from
qualification of all persisted layouts. JSON-containing types/actuals, broader
layouts and dictionary schedules, automatic OfflineTable dispatch, full types
and MV/projections remain open. Performance stays deferred; repository-wide
class decomposition and the overall goal are incomplete. Details:
[DYNAMIC_BULK_PART_FRONTIER.md](DYNAMIC_BULK_PART_FRONTIER.md),
`.landmark/evidence/dynamic-bulk-parts-w203.json`.

Previous finite public-part frontier (W202, 2026-10-06): direct nominal static
Nested complete-part reader/writer now delegates recursively to the shared
BinaryBulk owners. The new `write_uint64_nested_bulk_part` and
`NestedBulkColumnReader` APIs accept BinaryValue granules without a synthetic
JSON sibling. The UInt64 key roots the physical mark grid; Nested fields use
the flattened element domain. Three separate new owners isolate the column
reader, column writer and complete-part publication workflow.

The same exact 153 affected files pass 989 DEBUG and 989 RELEASE examples,
zero failures/errors/pending, guarded actual exits 0. Fresh final native
captures qualify LC(Nullable(String)), Variant(String, UInt64) and String
inside nominal Nested under both String profiles in both directions:
stock parts -> public reader; library parts -> stock ATTACH/CHECK/literal
SELECT. Per mode: two library ATTACHes, six CHECKs, 84 selected-value rows
across overlapping windows, and 106 unchanged published part files. Generated
bytes and normalized helper observations agree across modes. Disabling LC
replay triggers two unchanged-spec failures; 31 capture/report mutations per
mode are rejected. Scoped verdict: ROBUST.

No leaf serializer per Cartesian type product was introduced. Dynamic/JSON
inside this new direct API remain rejected until their structure-site state is
owned; COMPACT Variant and broader dictionary/layout schedules are unqualified.
This is a direct two-column Wide API, not automatic OfflineTable dispatch.
Full types, MV/projections and repository-wide class decomposition remain
open; performance stays deferred and the overall goal is incomplete. Details:
[NESTED_BULK_PART_FRONTIER.md](NESTED_BULK_PART_FRONTIER.md),
`.landmark/evidence/nested-bulk-parts-w202.json`.

Previous finite kernel frontier (W201, 2026-10-06): recursive Nested now reuses
the Array/implicit named Tuple cardinality law for LowCardinality staging and
occurrence census. Eight blanket specialized-Nested call-site guards were
removed; existing illegal child, explicit Dynamic-site, JSON/QBit and budget
boundaries remain. No serializer per Cartesian type product was introduced.

The same 144 affected files, including nine new W201 examples, pass 944 DEBUG
and 944 RELEASE examples, zero failures/errors/pending, actual guarded exits 0.
Fresh helpers in each mode decode four stock-created Wide Nested/Array(Tuple)
LC(Nullable(String))+String profiles, checking full/empty/later/final/zero mark
windows against literals. Root authenticates raw captures and 32 native value
observations per mode; all 80 part files per mode remain unchanged. Both modes
agree. A seeded census defect causes five runtime errors; six mutated reports
and a wrong expected native NULL literal are rejected. Scoped verdict: ROBUST.

This is recursive bulk read/write and stock-to-kernel qualification, not a new
public complete-part writer certificate. At that frontier the top-level Wide
Nested writer remained narrower; native Variant/Dynamic specialized parts, broader dictionary,
legacy/Compact/flattened layouts and JSON-as-Dynamic-actual remain open.
Full types, MV/projections and repository-wide class decomposition remain open;
performance stays deferred. Details:
[NESTED_SPECIALIZED_BULK_FRONTIER.md](NESTED_SPECIALIZED_BULK_FRONTIER.md),
`.landmark/evidence/nested-specialized-bulk-w201.json`.

Previous finite complete-part frontier (W200, 2026-10-06): public writer and
reader compose direct QBit actuals at root JSON shared paths, using existing
scalar/bulk/Object owners. Only two paired direct-QBit admission guards changed;
no serializer per recursive type product or new transpose algorithm was added.

Final focused DEBUG passes 33 examples; the same exact 138 affected files pass
901 DEBUG and 901 RELEASE examples, zero failures/errors/pending, actual serial
guarded exits 0. The final 948-file source/spec identity remains unchanged across
these gates, fresh helper builds and native captures. Each mode qualifies 48
stock/library Wide profile pairs: four carriers, three dimension/stride shapes,
shared versions 2/3 and String 0/1. Persisted empty typed/dynamic rosters prove
the shared-only route. Public full/middle/zero mark reads preserve raw bits,
nominal type and missing versus present-zero values.

Both native modes ATTACH/CHECK all 48 library parts and re-CHECK the stock
parts. Each whole/type/direct family has 864 observations (288 initial stock
plus 576 attached stock/library), not 864 distinct fixture rows. Root checks
raw process/SQL/file provenance, independent literal payloads, 18 semantic
mutations per mode and single/duplicate-capture controls. Normalized helper
reports and all 2016 generated files agree across modes. All 4080 published
stock/generated files remain unchanged. Native ATTACH's only allowed addition
is the exact 28-byte invalidated-system-columns metadata file on library parts;
the full active snapshots remain stable. Scoped verdict: ROBUST.

Recursive composition is the implementation model. Remaining work is legal
container storage contracts and their qualification, not a Cartesian product
of new leaf serializers: specialized wrappers/sites, JSON-as-Dynamic-actual,
broader layouts and MV/projections. Illegal ClickHouse nesting is a different
boundary from a library guard on a legal but unqualified layout. Static QBit
wrappers, declared typed-QBit Object paths and borrowed-envelope guards remain.
Full types, MV/projections and repository-wide class decomposition are still
open; performance stays deferred and the overall goal remains incomplete.
Details: [OBJECT_SHARED_QBIT_PARTS_FRONTIER.md](OBJECT_SHARED_QBIT_PARTS_FRONTIER.md),
`.landmark/evidence/object-shared-qbit-parts-w200.json`.

Previous finite internal-adapter frontier (W199, 2026-10-06): owned direct QBit
Dynamic scalar envelopes and ordinary direct QBit actual arms at admitted
Dynamic sites reuse existing QBit codecs across recursive bulk planning,
physical binding and Object shared-path Data serde. One per-site owner keeps
numeric planes, nominal identity and cumulative admission bounds; no serializer
per recursive product or second bit transposition algorithm was introduced.

Final focused DEBUG passes 29 examples; the same 136 affected files pass 897
DEBUG and 897 RELEASE examples, zero failures/errors/pending, actual serial
guarded exits0. The final 946-file source/spec identity remains unchanged
across these gates, fresh helper builds and native runs. Each mode inspects
48 stock Wide profiles (four QBit carriers, three dimension/stride shapes,
shared versions2/3, String0/1), authenticates 120 path records, 288 bucket/chunk
schedule records and 288 direct typed native rows, and preserves all 2064 source
part files. Independent literal planes, raw process/SQL/file provenance and
11 report/output mutations per mode qualify the finite scope; normalized
DEBUG/RELEASE observations agree. Scoped verdict: ROBUST.

This is not a public library-written QBit-in-JSON complete-part certificate:
no library part ATTACH/CHECK was executed. Direct static QBit wrapper and
borrowed/SharedVariant guards remain. Zero-row selection validates metadata
and shape, not unselected discriminator/value bodies. Next: public complete
QBit actual parts, then remaining recursive physical contracts and
JSON-as-Dynamic-actual storage. Full types, broader MV/projections and
repository-wide class decomposition remain open; performance stays deferred.
Details: [OBJECT_SHARED_QBIT_FRONTIER.md](OBJECT_SHARED_QBIT_FRONTIER.md),
`.landmark/evidence/object-shared-qbit-w199.json`.

Current finite complete-part frontier (W198, 2026-10-06): public writer and
reader compose ordinary Nested actuals and an Array(named Tuple) control in
root JSON shared ADVANCED v2 / CHUNKED v3, String profiles 0/1. No production
change or serializer per recursive product was needed. The existing writer's
always-spill policy preserves nominal type and stock direct-path readability;
it does not reproduce ClickHouse's insertion/merge roster-selection policy.

Focused DEBUG passes 16 examples; the same 130 affected files pass 857 DEBUG
and 857 RELEASE examples, zero failures/errors/pending, actual exits 0. The
943-file source/spec identity remains unchanged across final gates. Fresh
helpers create eight Wide parts per mode with the public writer, without
post-publication lane replacement, then read all stock/library parts through
public full/middle/zero mark windows. Prefix versions and String profiles are
authenticated from persisted metadata, not echoed fixture labels.

Both native modes ATTACH/CHECK eight generated parts, re-CHECK eight stock
parts, compare 128 full / 64 middle whole-Object rows and 192 independent typed
path rows per mode, and authenticate zero selections, persisted PKs and nominal types.
Root reconciles raw process/byte provenance and 680 unchanged files per mode;
all 336 generated files and normalized helper observations agree between modes.
Eight oracle mutations per mode and single/duplicate-capture controls reject.
Scoped verdict: ROBUST for this finite corpus, not all recursive products.

Next after W199's internal QBit adapter: public QBit complete-part certificates,
then remaining specialized wrapper/site schedules and JSON-as-Dynamic-actual
storage. Full types, broader MV/projections and repository-wide one-class-per-file
decomposition remain open. Performance stays deferred; the overall goal is
incomplete. Details: [OBJECT_SHARED_NESTED_FRONTIER.md](OBJECT_SHARED_NESTED_FRONTIER.md),
`.landmark/evidence/object-shared-nested-parts-w198.json`.

Previous finite internal frontier (W197, 2026-10-06): ordinary Nested actual
arms now compose the existing Array/implicit named Tuple owners across Dynamic
bulk planning, physical stream binding and Object shared-path prefix/body
serde. The nominal Nested descriptor is preserved; no serializer per recursive
type product was introduced. Specialized Nested children (LowCardinality,
Variant, Dynamic) and QBit/JSON actual-path guards remain unchanged.

Focused DEBUG passes 20 examples. The same 129 affected files pass 855 DEBUG
and 855 RELEASE examples, zero failures/errors/pending, actual exits 0, with
unchanged 942-file source/spec identity across final gates. Fresh helpers in
both modes read two stock Wide CHUNKED v3 parts (Nested and Array(named Tuple)
control), preserve populated/pathless/empty rows and re-encode four Data/event
records per mode byte-for-byte. Root authenticates literal bytes, callbacks,
nominal identity and schedules; four report mutations per mode are rejected.
Both reports are identical and all 86 source part files remain unchanged.
Separate stock CHECK, whole-Object, dynamicType and direct-path queries pass.
Scoped verdict: ROBUST for this finite internal adapter corpus, not complete
library-written Nested actual parts or all recursive products.

Next: remaining specialized wrapper/site schedules and their complete-part
read/write certificates, including QBit and JSON-as-Dynamic-actual per-path
storage. Full types, broader MV/projections and repository-wide class
decomposition remain open. Performance stays deferred; the overall goal is
incomplete. Details: [OBJECT_SHARED_NESTED_FRONTIER.md](OBJECT_SHARED_NESTED_FRONTIER.md),
`.landmark/evidence/object-shared-nested-w197.json`.

Previous qualified frontier (W196, 2026-10-06): Object shared-path LowCardinality
reuses the recursive bulk/storage codec with explicit prefix/body callbacks
and an additional-keys-only dictionary policy. Standalone bulk encoding keeps
its part-global default; no serializer per recursive type product was added.
The same 117 affected files pass 772 DEBUG and 772 RELEASE examples, zero
failures/errors/pending, with actual guarded exits 0 and unchanged 941-file
source/spec identity across final suites, fresh helper builds and native runs.

Finite native qualification covers root JSON shared ADVANCED v2/CHUNKED v3,
String profiles 0/1, actual LowCardinality(String) and Array(LC(UInt8)) paths,
missing paths, empty strings/arrays and default values. Both modes ATTACH/CHECK
eight stock/library Wide parts, compare 64 full and 32 middle whole-Object
rows, authenticate zero selections, and compare 96 independent direct-path
result rows. All 168 generated files and normalized helper observations agree
between modes. Root checks authenticate process/byte provenance and reject
11 mutations per mode plus same-length stdout substitution. Scoped verdict:
ROBUST for this corpus, not all recursive layouts or arbitrary LC schedules.

The native RED demonstrated why base serde alone is insufficient: Copy and
CHECK passed while direct path reads failed. JSON's aliased Compact-style Data
getter requires LC flags followed by inline additional keys, not concatenated
standalone dictionary/index lanes. The explicit storage policy fixes that
contract while retaining shared scalar encoding, traversal and caller budgets.

The next work at W196 was to qualify remaining recursive physical wrapper
contracts, including Nested, QBit and JSON-as-Dynamic-actual per-path storage.
Its ordinary Object dynamic-path facade guard was a separate boundary, not a
claim that always-spill SharedVariant cannot carry Nested envelopes. Legacy
Dynamic profiles, Compact advanced parts, insertion/merge roster policy, full
types, broader MV/projections and repository-wide class decomposition remained
open. Details: [OBJECT_SHARED_LOW_CARDINALITY_FRONTIER.md](OBJECT_SHARED_LOW_CARDINALITY_FRONTIER.md),
`.landmark/evidence/object-shared-low-cardinality-w196.json`.

Previous qualified frontier (W195, 2026-10-06): paired complete Wide Object
shared ADVANCED/ADVANCED_CHUNKED read/write composes the W192 Copy, W193 path
Data and W194 physical bucket owners. Native qualification is finite: root
JSON and Array(JSON), populated/empty shared storage, versions 2/3, and actual
shared String/NULL values. Both fresh DEBUG and RELEASE runs independently
ATTACH/CHECK 16 parts, compare 128 full and 64 middle rows, verify empty
selections, and compare 192 direct path rows per mode. Whole-object and
independent path reads both pass. All 312 generated files are byte-identical
between modes. The same 106 affected spec files pass 664 examples per mode,
zero failures/errors/pending, actual guarded exits 0.

The native path falsifier exposed a composition defect, not missing String
serde: part metadata advertised String version 0 while child path encoding
used version 1. Explicit profile propagation fixes that boundary without
changing the separate Copy framing selector or blindly bumping typed siblings.
Offline reconciliation now respects exact Object statistics mark boundaries,
stock/library metadata rosters and the producer's two-layer invocation records.
Historical checkpoints below and in the frontier document describe earlier
source states, not the current qualified result.

The next work at W195 was to complete physical wrapper contracts for legal recursive types
and qualify their paired writer/reader branches, including LowCardinality,
Nested, QBit and JSON-as-Dynamic-actual per-path storage. Reuse existing child
codecs; do not enumerate or implement a serializer per type product. Compact
advanced parts, full types, broader MV/projections and repository-wide class
decomposition remain open. Performance is deferred; the overall goal is
incomplete. Details: [OBJECT_SHARED_ADVANCED_FRONTIER.md](OBJECT_SHARED_ADVANCED_FRONTIER.md),
`.landmark/evidence/object-shared-advanced-parts-w195.json`.

Previous internal foundation (W194, 2026-10-06): paired schema-agnostic Wide
six-lane Object shared bucket read/write composes existing path Data/event
tapes, not a scalar serializer per recursive type product. Separate public
owners preserve physical parent rows, logical chunks, paths and actual compressed
coordinates. The named transport position API shares writer frame arithmetic;
query-aware batch preflight, early depth/wire guards, EOF aliases, repeated
callbacks, complete consumption and detached ownership have falsifiers.
The same 100 affected files pass 640 DEBUG and 640 RELEASE examples, zero
failures/errors/pending, actual guard exits 0, with unchanged 927-file src/spec
identity. Fresh helpers authenticate 72 source lanes/eight profiles/12 buckets,
then write and reread two frame schedules under cumulative caller budgets;
all 289 output files per mode are checked and DEBUG equals RELEASE. Independent
pinned native decompression succeeds for all nonempty generated lanes: 208
processes and 1,040 authenticated artifacts. Ruby independently resolves the
recompressed pointers and compares paths, values and callbacks with stock and
authored fixtures. All 33 root controls pass, including same-length native
stdout substitution. Scoped verdict: ROBUST for this finite String/NULL
physical-lane prerequisite, not all recursive products or complete parts.
No full-part ATTACH/CHECK or persisted v2/v3 admission was run; those guards
stay unchanged. Next: combine Copy and physical buckets into paired parts,
then qualify whole-object AND independent path readbacks. Full types, broader
MV/projections and decomposition remain open; performance is deferred and the
overall goal is incomplete. Details: [OBJECT_SHARED_ADVANCED_FRONTIER.md](OBJECT_SHARED_ADVANCED_FRONTIER.md),
`.landmark/evidence/object-shared-physical-w194.json`.

Previous internal foundation (W193, 2026-10-06): paired exact-path Object shared
Data serde composes existing recursive Dynamic/Bulk codecs with an explicit
Compact prefix/body event schedule. Data/tape, getter event, tape reader,
decode result and layout codec have separate files. Named no-statistics-prefix
APIs preserve complete Dynamic metadata and the old public decode arity.
Independent falsifiers cover prefix ordering, ArrayElements levels across
Dynamic arms, escaped BASIC Map TupleElement names, early nested depth guards,
detached ownership and cumulative budgets. The same 95 affected files pass
585 DEBUG and 585 RELEASE examples, zero failures/errors/pending, actual guard
exits 0, with unchanged 911-file source/spec identity across final gates.
Both freshly rebuilt helpers exactly decode/reencode 34 path records from
42 chunks/eight authenticated immutable W191 profiles: 1,347 original Data
bytes, String actual values and NULL, including PLAIN and COMPACT granules.
Ruby separately re-derives values, raw slices and event positions from retained
native evidence, compressed metadata coordinates and W192/authored fixtures.
All 32 final root controls pass, including forged input/output, actual CLI
comparison enforcement and same-length raw SHA substitution. Scoped verdict:
ROBUST for this exact-Data/event prerequisite, not all recursive products.
Wire-work accounting includes intermediate copies and is not file size or RSS.
No new native capture, full-part ATTACH/CHECK or persisted v2/v3 admission was
run. Next: compositional physical lanes and compressed-offset mapping, then
paired complete-part qualification with whole-object AND independent path reads.
Full types, broader MV/projections and decomposition remain open; performance
is deferred and the overall goal remains incomplete. Details and evidence:
[OBJECT_SHARED_ADVANCED_FRONTIER.md](OBJECT_SHARED_ADVANCED_FRONTIER.md),
`.landmark/evidence/object-shared-path-w193.json`.

Previous internal foundation (W192, 2026-10-06): paired exact-chunk Object shared
Copy serde delegates recursive actual values to the existing Dynamic child
codec. Dictionary, detached streams and payload codec have separate files.
Bucket-ordinal dictionaries, per-row UInt64 sizes, implicit index widths,
outer String frames, opaque paths and cumulative caller budgets are checked
before count-derived allocations. Valid-but-unadmitted child types remain
unsupported rather than being mislabeled as corrupt. The same 84 affected
files pass 524 DEBUG and 524 RELEASE examples, zero failures/errors/pending,
actual guard exits 0, with unchanged source/spec identities across both gates.
Fresh helper builds exactly decode/reencode 42 chunks from the authenticated
immutable W191 stock capture: eight profiles, 40 logical rows and 36 entries.
Ruby separately derives chunk slices, binds literals to fixed fixture constants
and authenticated native SQL, and compares both helpers with raw bytes and
authored rows. Read wire is 4,116 bytes including metadata; Copy-only write wire
is 754 bytes. All 26 root controls pass, including mutated raw bytes, reset wire
counters, poisoned values and a real CLI self-test/comparison bypass falsifier.
Scoped verdict: ROBUST for this normalized exact-Copy prerequisite and finite
corpus. Native actual values here are String; recursive unit cases do not
certify every persisted type/layout product. No new native capture or full-part
ATTACH/CHECK was run for W192. Persisted advanced v2/v3 remains rejected.
Next: per-path Data/substream state and compressed-coordinate mapping, then
paired part qualification with whole-object AND independent path reads.
Full types, broader MV/projections and decomposition remain open; performance
is deferred and the overall goal is incomplete. Details and evidence:
[OBJECT_SHARED_ADVANCED_FRONTIER.md](OBJECT_SHARED_ADVANCED_FRONTIER.md),
`.landmark/evidence/object-shared-copy-w192.json`.

Previous internal foundation (W191, 2026-10-06): a detached, byte-ordered Object
shared chunk metadata owner and paired codec compose under one caller-owned
budget. They preserve UInt64 row/transport coordinates, opaque paths, zero-row
records and exact-blob consumption, with count/suffix preflight before path
materialization. Each owner has its own file. The same 82 affected files pass
503 DEBUG and 503 RELEASE examples, zero failures/errors/pending, actual guard
exits 0. Both rebuilt helper modes decode and exactly reencode 64 actual stock
ADVANCED/CHUNKED records across eight root/Array and empty-control profiles.
Root separately reconciles 100 retained invocations, 248 stream-file hashes,
16 available metadata hashes, 92 compressed frames and 3,362 raw structure
bytes against both helper outputs; ten helper controls pass in both modes.
Scoped verdict: ROBUST for this metadata prerequisite and finite capture, not
persisted ADVANCED read/write admission or general part integrity. Other
nonstream metadata is roster/literal checked, not individually hash-certified.
The version-2/3 document guards remain strict. Full paired advanced payload
owners and stock whole-object plus independent path readback are next;
remaining types, broader MV/projections and decomposition stay open.
Performance is deferred and the larger goal remains incomplete. Details:
[OBJECT_SHARED_ADVANCED_FRONTIER.md](OBJECT_SHARED_ADVANCED_FRONTIER.md).

Current qualified capability (W190, 2026-10-06): Object-v3 shared
MAP_WITH_BUCKETS reuses the existing Array(Tuple(String,String)) codec with
explicit per-site 1..256 bucket state, zero-key ClickHouse SipHash64 placement,
checked rejoining and complete physical naming/mark ownership. Version-1
reader binding fanout is preflighted against borrowed node/edge and separate
physical-name budgets before snapshots; MAP-0 and wire accounting are preserved.
The same 81 affected files pass 493 DEBUG and 493 RELEASE examples, zero
failures/errors/pending, actual guard exits 0. Both helper modes read stock and
write parts accepted by stock ATTACH/CHECK for root JSON and Array(JSON) with
2/32 buckets, plus an empty-shared one-bucket control. Direct/table consumers
pass full/middle/zero windows. Root reconciles 26 processes, 52 captures,
20 utility inputs, 1,792 stream files, 240 native/480 Crystal literal rows and
60 schema rows; all 488 generated library files match DEBUG versus RELEASE.
Scoped verdict: ROBUST for these finite normalized hashed Wide/LZ4, plain-mrk2
witnesses and guards. Unit 256-bucket admission is not a native part certificate.
ADVANCED/CHUNKED, other unqualified wrapper/layout products, remaining types,
broader MV/projections and decomposition stay open; performance is deferred
and the larger goal is incomplete. Details and continuation:
[OBJECT_SHARED_BUCKETS_FRONTIER.md](OBJECT_SHARED_BUCKETS_FRONTIER.md).

Previous qualified capability (W189, 2026-10-06): declared typed-Dynamic JSON
lanes now compose BASIC/COMPACT physical discriminator framing with the existing
recursive BinaryBulk serde, including declared Array(Dynamic) and the tested
Variant(Array(Dynamic), String) path. A separate one-class/file framing adapter
bounds expansion before allocation; reads discover mode independently per
physical lane, including zero selections. Actual rosters, site identity,
enclosing occurrence schedules and physical parent rows remain distinct.
The same 72 affected files pass 419 DEBUG and 419 RELEASE examples, zero
failures/errors/pending, actual guard exits 0. Both rebuilt helper modes read
stock and write parts accepted by stock ATTACH/CHECK in BASIC and COMPACT for
one/repeated Array(Tuple(JSON,JSON,UInt64)) profiles with direct and array typed
Dynamic paths, independent rosters, NULL and shared spills. Root separately
reconciles each run's 19 process records, 40 capture hashes/sizes, 16 utility
inputs, 276 stream files, 48 native literal rows and 16 discriminator lanes.
All 154 library files per discriminator mode match DEBUG versus RELEASE.
Scoped verdict: ROBUST for finite normalized hashed Wide/LZ4, plain-mrk2,
Object-v3/one-bucket shared-MAP profiles and tested guards; not every recursive
product, layout or the full suite. The legacy BASIC adapter and dedicated W185
writer remain unchanged. Other wrappers/layouts, remaining types, broader
MV/projections and decomposition stay open; performance remains deferred and
the larger goal is incomplete. Details and continuation:
[OBJECT_TYPED_DYNAMIC_COMPACT_FRONTIER.md](OBJECT_TYPED_DYNAMIC_COMPACT_FRONTIER.md).

Previous qualified capability (W188, 2026-10-06): the common recursive Array/Tuple
JSON path admits COMPACT as well as BASIC child Dynamic discriminators, without
a separate serializer per type combination. A shared non-allocating validator
checks mode-specific framing and preserves physical parent rows separately from
logical child counts. Empty child groups emit no body; persisted mode is read
from bytes rather than inferred from the outer schema. Root and declared typed
Dynamic guards remained strict in that slice; W189 supersedes the declared
typed-Dynamic restriction. The dedicated W185 writer remains BASIC-only.
The same 69 affected spec files pass 404 DEBUG and 404 RELEASE examples with
zero failures/errors/pending and actual child/guard exits 0. Both helper modes
read stock and write parts accepted by stock ATTACH/CHECK in COMPACT and BASIC,
with exact schemas, authored rows and full/middle/zero public-table windows.
Root independently reconciles actual process/capture/stream evidence and stock
plus library COMPACT discriminator literals/physical marks. All 126 COMPACT and
114 BASIC generated library files match between DEBUG and RELEASE; BASIC also
matches W187 byte-for-byte. Scoped verdict: ROBUST for finite normalized hashed
Wide/LZ4, plain-mrk2, Object-v3/one-bucket shared-MAP profiles, not every recursive
product or the full suite. Unselected payload authenticity, RSS bounds and
fresh-master runtime compatibility are not claimed. Typed-Dynamic COMPACT was
the next frontier (now addressed in W189); other wrappers/layouts, remaining
types, broader MV/projections and class
decomposition remain open; performance is deferred and the larger goal is
incomplete. Details and continuation:
[JSON_RECURSIVE_STORAGE_FRONTIER.md](JSON_RECURSIVE_STORAGE_FRONTIER.md).

Previous qualified capability (W187, 2026-10-06): a common recursive owner
composes Array and Tuple edges around JSON sites and existing JSON-free Bulk
leaves. Arrays derive checked incoming/child occurrence schedules while all
lanes preserve root physical mark rows and inherited size levels. Equal nominal
JSON siblings retain independent actual state. The writer, staged publisher,
direct reader and typed table path use this plan; W185's dedicated Array(JSON)
API and W186's root Tuple path remain compatible.
The same 66 selected files pass 392 DEBUG and 392 RELEASE examples with zero
failures/errors/pending and actual child/guard exits 0. Both helper modes read
stock one/repeated-Array Tuple(JSON,JSON,UInt64) parts, and stock ATTACH/CHECK
accepts their library-written counterparts with exact schemas and authored
full/middle rows. Root independently reconciles each mode's three processes,
eight captures, 196 stream-file hashes/sizes and 48 native literal row records;
114 library files match between modes. Scoped verdict: ROBUST for these finite
normalized hashed Wide/LZ4, plain-mrk2, Object-v3/shared-MAP BASIC profiles.
Stock-default COMPACT below Array, other enclosing wrappers/layouts, remaining
types, broader MV/projections and full table decomposition stay open. Logical
owner budgets are not RSS limits; the narrower offline UInt64-PK candidate API
is not widened. The larger goal is incomplete and performance remains deferred.
Details and continuation:
[JSON_RECURSIVE_STORAGE_FRONTIER.md](JSON_RECURSIVE_STORAGE_FRONTIER.md).

Current qualified capability (W185, 2026-10-06): canonical `Array(JSON(...))`
composes the existing Object owners in normalized hashed Wide/LZ4 parts with
plain adaptive marks, one-bucket shared MAP and BASIC child Dynamic mode.
Separate parent rows and child occurrences preserve empty arrays and nonzero
read origins. New column reader/writer/files, staged publisher/metadata and
typed table adapter have separate files; root metadata parsing is shared while
its declaration-first error contract remains unchanged. Batches expose
`array_object_documents_for(column)` without implicit flattening.
The same 46 selected specs pass 296 DEBUG and 296 RELEASE examples in six serial
cohorts per mode, all twelve actual child/guard exits 0. Both rebuilt helper
modes read stock mixed/all-empty parts, publish a part accepted by stock
ATTACH/CHECK, and match authored full/middle rows and exact schema. Root
reconciles six process statuses, 134 hashes and identical values plus all 22
generated library files between modes. Scoped verdict: ROBUST for this finite
slice, not every recursive product or the full suite. Logical codec/grid budgets
remain distinct from bounded metadata/name/transport contexts; they do not cap
RSS or decoder workspace. General persisted wrappers/layouts, remaining types,
broader MV/projections and full table decomposition stay open; performance is
deferred. The larger objective is not complete. Details and continuation:
[JSON_RECURSIVE_STORAGE_FRONTIER.md](JSON_RECURSIVE_STORAGE_FRONTIER.md).

Current internal foundation (W184, 2026-10-06): `StorageOccurrenceGrid` separates
positive physical parent rows from nonnegative logical child counts. Explicit
paired Object/Dynamic/discriminator child APIs reuse existing owners and one
borrowed budget; BASIC child groups may be empty while root guards stay strict.
The physical lane seam keeps parent rows in adaptive marks. Root executes 26
selected specs in three serial cohorts per mode: 181 DEBUG and 181 RELEASE
examples, zero failures/errors/pending, six actual child/guard exits 0. Mixed
and all-empty compressed file pairs reopen with exact bytes/coordinates; a
separate authored probe inspects raw mark rows. Scoped verdict: ROBUST for this
foundation only. Caller-supplied counts are not yet derived from enclosing
offsets/selections; structural site/state/profile ownership, names/discovery,
statistics and complete-part/table wiring remain next. No new stock whole-part
qualification or performance claim. Source pins, evidence, retained compile
failures and continuation:
[JSON_RECURSIVE_STORAGE_FRONTIER.md](JSON_RECURSIVE_STORAGE_FRONTIER.md).

Current investigation (W183): three stock Wide ArrayJSON/root JSON profiles
and five primitive-lane decompressions verify the separate outer-row/child-count
contract, including entirely empty child marks. No Crystal storage gate changes.
The site-aware recursive storage design and exact probe boundaries are in
[JSON_RECURSIVE_STORAGE_FRONTIER.md](JSON_RECURSIVE_STORAGE_FRONTIER.md).

Current qualified capability (W182, 2026-10-06): nominal JSON composes through
the existing recursive scalar visitors beneath Array/Tuple/Map/Nullable/
Variant/Nested, inside JSON typed/runtime paths and as a Dynamic actual type.
Nested path metadata and values share enclosing budgets at rebased depths;
repeated shared owners are charged per occurrence. Upstream child-admission
laws and physical/bulk/borrowed/persisted Object guards remain separate.
The same 47 selected specs pass 335 DEBUG and 335 RELEASE examples in six serial
cohorts per mode, with all twelve actual child/guard exits 0 and no failures/
errors/pending. Root reconciles 1,035 immutable Crystal/Ruby inputs and 1,369
fixture files. Thirty actual helper-output files match between modes; pinned
stock passes 15 paired scalar profiles with 32 successful process records and
222 native artifact/input hash checks. Both helper modes consume and re-encode
actual stock captures. A seeded skipped nested preflight fails four unchanged
guards before exact restoration and final gates. Scoped verdict: ROBUST for
these laws and finite witnesses, not every recursive product, the full suite,
new JSON parts, fresh-master runtime or performance. Remaining persisted
layouts/path semantics, types and broader MV/projections stay open; performance
remains deferred. Exact scope, commands, failed attempts, warning and evidence:
[JSON_NESTED_SCALAR_FRONTIER.md](JSON_NESTED_SCALAR_FRONTIER.md).

Previous capability checkpoint (W181, 2026-10-05): JSON structured scalar paths
reuse the existing recursive codec for LC, Variant, Dynamic, Nested and supported
SimpleAggregateFunction wrappers. Static typed-schema admission is distinct
from runtime tagged admission; static Interval/BFloat16/Nullable(Nothing) and
non-String Map keys are corrected from W180 false admissions, without banning
their represented runtime routes. Wrapper values and Dynamic actual descriptors
share constructor and codec budgets/depth; no physical admission is widened.
The same 42 selected specs pass 309 DEBUG and 309 RELEASE examples in six serial
cohorts per mode; all twelve actual child/guard exits are 0 with zero failures/
errors/pending, 1,000 unchanged Crystal inputs and 1,369 fixture files. Actual
DEBUG/RELEASE outputs match across 31 fixture files. Pinned stock passes 15 paired
scalar profiles and ten exactly classified expected refusals; root reconciles
42 actual process statuses and 243 native artifact/input hashes. Both helper
modes consume and re-encode the actual stock captures. A seeded omitted Dynamic
descriptor visit fails two unchanged constructor guards before exact restoration
and final gates. Scoped verdict: ROBUST for these witnesses and budget laws,
not all recursive products, the full suite, new JSON parts or a fresh-master
runtime build. Nested nominal JSON was open at W181 and is superseded by W182;
persisted layout/state work remains open,
as do remaining types and broader MV/projections; performance remains deferred.
Scope, exact gates, failed attempts, source/runtime pins and evidence decay:
[JSON_RECURSIVE_SCALAR_FRONTIER.md](JSON_RECURSIVE_SCALAR_FRONTIER.md).

Previous capability checkpoint (W180, 2026-10-05): a root nominal JSON v0
descriptor and owned flattened structured RowBinary row now have paired codecs.
Four narrow owners have separate files; typed-path metadata remains distinct
from generic value children and from the older persisted ObjectDocument profile.
Caps retain nominal identity, not scalar cardinality limits. Runtime Nothing
NULL becomes absence; typed Nullable NULL is preserved. The closed child grammar,
shared budget laws and parent/Dynamic/borrowed/bulk/Object refusal boundaries are
explicit, including empty values and zero read windows.
The same 33 selected specs pass 245 DEBUG and 245 RELEASE examples in five serial
cohorts per mode, with all ten actual child/guard exits 0 and zero failures/errors/
pending. Root reconciles 996 unchanged Crystal inputs and 1369 fixture files.
Actual DEBUG/RELEASE encoder outputs match across 15 fixture files. The separately
pinned stock runtime passes seven paired descriptor/row profiles, with 23 actual
exit-zero signal/timeout-free processes and 129 reconciled artifact/input hashes;
both helper modes decode and re-encode the captured stock bytes. An executed
early-bulk-guard bypass fails the unchanged negative assertion; exact restoration
and final focused gates pass. Scoped verdict: ROBUST for these laws and finite
witnesses, not the full repository, every recursive child product, whole JSON
parts or a fresh-source runtime build. General JSON layouts/path/SKIP semantics,
remaining types and broader MV/projections remain open; performance is deferred.
Exact API, stock profiles, failed attempts, guard warning, rosters and decay:
[JSON_BINARY_KERNEL_FRONTIER.md](JSON_BINARY_KERNEL_FRONTIER.md).

Current architecture checkpoint (2026-10-05, VERIFIED within the declared slice):
the first table-facade slice moves seven existing numeric Map row/slice owners
and `WidePartTableBatch` into eight owner-named files, plus one alias-only file.
`WidePartTable` falls from 7,312 to 4,930 lines; Batch remains 2,051 lines.
Root verifies nine byte-identical bodies and unchanged aliases against
`85fb22c`, and an executed owner-copy mutation fails five unchanged assertions
before exact restoration. The same 19 selected regression specs pass 111 DEBUG
and 111 RELEASE examples in seven serial cohorts per mode, zero failures/
errors/pending and all fourteen actual child/guard exits 0. Root independently
reconciles 987 immutable live Crystal inputs and 1,407 unchanged fixture files.
The first larger RELEASE cohort exceeds the unchanged 12-GB guard and is not
counted as green; limits are not relaxed. Scoped verdict: ROBUST for this
eight-owner extraction and selected controls. This is behavior-preserving decomposition,
not new type/storage admission, performance evidence or a completed architecture
refactor. Remaining responsibility seams and exact checks are recorded in
[TABLE_CLASS_DECOMPOSITION.md](TABLE_CLASS_DECOMPOSITION.md).

Current qualified capability (W179, 2026-10-05):
QBit now bridges the existing dedicated reader/writer into nominal binary
descriptors, owned exact-bit values, scalar RowBinary and normalized bulk
planes. Int8/BFloat16/Float32/Float64 admit root QBit and direct Nullable(QBit),
including nondefault stride. Three narrow codec owners have separate files;
the existing plane codec remains the only bit-transposition owner. Container,
Dynamic actual, borrowed/typed Object and Count-argument products stay closed,
including empty selections. The typed Object boundary had an executed RED and
now has narrow plan/read-schema guards.
The separately pinned native runtime passes 24 profiles in each direction,
with all 410 process records and 2,208 copied stock-file hashes reconciled by
root. Fixtures explicitly pin the full existing W103 Wide/LZ4/plain-mark
profile; current-server defaults and per-column serializers are not qualified.
The same 78 selected specs pass 694 examples in DEBUG and 694 in RELEASE,
partitioned into six disjoint serial cohorts per mode. All twelve actual
child/guard exits are 0, with zero failures/errors/pending and 977 immutable
code inputs. Both modes reproduce the 24 native-qualified QBit parts and
63 native-qualified Count parts byte-for-byte. An executed physical-metadata
budget bypass fails the unchanged assertion; exact source restoration and
final gates pass. Scoped verdict: ROBUST for this bridge and finite paired
witnesses, not arbitrary recursive QBit, the full repository or performance.
The W179 source snapshot is clean/shallow/unbuilt `29e0e201`, distinct from
executed stock build `d9bcb5ab`; twelve decisive QBit/Count/descriptor files
are hash-identical to its previous source snapshot. A subsequent source-only
refresh now pins public master `ef037e60` in a separate clean depth-1 checkout.
Root compares six bounded directories and independently hash-checks 24 decisive
JSON/Dynamic/QBit/Count/descriptor owners as unchanged. The new `uniq` state
version and Native version-alignment changes are not a new qualified library
capability. Three stock RowBinary probes expose the final-SKIP-prefix boundary
before generic JSON implementation; they do not qualify a fresh-source build.
See [CLICKHOUSE_SOURCE_REFERENCE.md](CLICKHOUSE_SOURCE_REFERENCE.md) for exact
snapshot, scope, source anchors, observed probe values and decay conditions.
Scope, exact roster, failed profile attempts, guard warning and current evidence:
[QBIT_BINARY_KERNEL_FRONTIER.md](QBIT_BINARY_KERNEL_FRONTIER.md).

Previous capability checkpoint (W178, 2026-10-05): ordinary Count now retains a bounded
canonical argument descriptor instead of a closed three-signature discriminator.
The argument is immutable nominal metadata, not a physical value child; Count
keeps one VarUInt state lane. Separate grammar, canonical parse policy and
aggregate admission owners are loaded, and the shared storage-plan gateway
retains full descriptor identity. `Nullable(Nothing)`'s transformed
`nothingUInt64` identity, noncanonical Decimal-width aliases, Count-containing
arguments and unqualified outer/storage products remain refused.
The native component passes 63 canonical profiles in each direction; root
reconciles all 1,325 statuses and input/output hashes, literal values and runtime
pins. The same 64-spec coverage passes 582 examples in DEBUG and 582 in RELEASE,
each partitioned into four disjoint serial cohorts, with zero failures/errors/
pending, child/guard exit 0 and 970 immutable code-input hashes. The combined
RELEASE compiler exceeded the unchanged 12-GB guard; that attempt is not counted.
Root verifies that both modes' 63 generated parts are byte-identical to the
native-qualified inputs. An executed descriptor-equality bypass fails two
unchanged negative assertions; exact restoration and final gates pass. Scoped
verdict: ROBUST for the declared canonical metadata law and finite paired
witnesses, not all recursive argument products or the complete repository suite.
A fresh clean, unbuilt depth-1 source snapshot is pinned to
`29e0e201c786933171818f17c0fefc2bb11ec0a2`, distinct from executed stock
`26.10.1.1201` / `d9bcb5ab`. Root hash-checks Luna's 16-file comparison with no
differences; this is not a fresh-master runtime certificate. The binary header
reserves removed timezone-bearing Time tags 0x33/0x35, so strictly append-only
type definitions are not an invariant. Remaining paired types/layouts, general
MV/projections, large-facade decomposition and arbitrary-schema writing stay
open; memory/performance is deferred. Scope, commands and continuation:
[AGGREGATE_COUNT_ARGUMENTS_FRONTIER.md](AGGREGATE_COUNT_ARGUMENTS_FRONTIER.md).

Previous capability checkpoint (W177, 2026-10-05): the three exact Count state
signatures now reach ordinary typed table scans, physical-row windows,
whole candidate granules and offline column `.values`. Batches and retained
values preserve the exact nominal BinaryValue descriptor; numeric aliases and
Count projection payloads stay closed. Count-only selection eagerly checks
the hidden UInt64 sibling's name and complete row/mark axes across all parts,
before callbacks. Offline consumers bind the catalog's exact bare two-column
MergeTree DDL and simple UInt64 ORDER BY key, even when no candidates exist.
This is not server Active-state proof, generic aggregate execution/finalization,
a new TUI renderer or whole-scan payload-error callback atomicity.
Root passes 254 DEBUG and 254 RELEASE examples across the same 31 selected
specs, zero failures/errors/pending, actual child/guard exit 0 and immutable
inputs. The independent stock literal oracle checks all three profiles and
165 two-part windows; paired library parts with different mark grids also
pass. A seeded cross-part sibling-name bypass fails exactly the unchanged
negative assertion; exact restoration, source/log and 39-file stock inventory
hash reconciliation pass. Scoped verdict: ROBUST within the declared consumer
profiles, not all AggregateFunction states/layouts. Four responsibility owners
have separate files; large-facade decomposition remains unfinished. Memory/
performance remains deferred. Fresh source `095fae58` is unbuilt and distinct
from the reused executed stock `d9bcb5ab`; no new native writer run is counted.
Exact API, scope, rosters, evidence, decay and continuation:
[AGGREGATE_COUNT_CONSUMERS_FRONTIER.md](AGGREGATE_COUNT_CONSUMERS_FRONTIER.md).

Previous capability checkpoint (W176, 2026-10-05): the three W175 nominal Count
profiles now have paired complete Wide/LZ4 parts with one sorted UInt64 key.
The dedicated reader consumes canonical VarUInt states independently per mark,
verifies bounded Count frame checksums before decoding and limits one public
call to 65,536 rows. The writer checks input identity/order/limits, then staged
metadata, key/index axes and nominal/value readback before exclusive publication.
Five cohesive Count owners have separate files (storage plan, state decoder,
serialization profile, stream writer, staged validator); existing facade
visibility and other aggregate refusal boundaries remain intact.
Root passes 89 DEBUG and 89 RELEASE examples across the same ten selected specs,
zero failures/errors/pending, actual child/guard exit 0 and immutable inputs.
Two fresh native runs reconcile 142 actual pinned-stock statuses and exact
full/middle/empty values/schema/part axes; DEBUG/RELEASE output parts are
byte-identical. CHECK-valid 128-to-129 values fail the unchanged literal oracle.
Executed staged nominal/value and mark-boundary bypasses fail unchanged guards;
exact restoration passes. Scoped verdict: ROBUST for the explicit profiles,
not all AggregateFunction states, arbitrary schemas/layouts or reader key
provenance. Whole-file checksum verification is not generally implemented by
the existing size-check API; the new integrity guard is Count-frame-specific.
Count table/catalog consumers remain refused. Other aggregate states, recursive
type/layout products, broader SAF, general MV/projections and large-facade
decomposition remain open. Memory/performance remains deferred. Fresh clean
depth-1 source `095fae58` is unbuilt, separate from executed stock `d9bcb5ab`.
Exact commands, scope, evidence, decay and next frontier:
[AGGREGATE_COUNT_WIDE_FRONTIER.md](AGGREGATE_COUNT_WIDE_FRONTIER.md).

Previous capability checkpoint (W175, 2026-10-05): paired logical
`AggregateFunction(count)`, `AggregateFunction(count, UInt64)` and
`AggregateFunction(count, Nullable(UInt64))` now retain nominal identity
through descriptor, known-type scalar/envelope and ordinary normalized bulk
codecs. Version 0/no parameters is the explicit profile; Count's state is
VarUInt, not fixed-width UInt64 or a finalized-column alias. Descriptor
arguments have separate budgeted metadata edges, not physical value children.
Composition, borrowed JSON/shared and Dynamic products remain refused.
Root passes 191 DEBUG and 191 RELEASE examples across the same 31 selected
specs, zero failures/errors/pending and actual child/guard exit 0. Reciprocal
pinned-stock RowBinary checks cover all three profiles and UInt64::MAX; two
executed nominal/borrowed guard bypasses fail unchanged assertions, and exact
restoration/input/log-hash reconciliation passes. Scoped verdict: ROBUST for
canonical logical bytes, not all stock-accepted malformed inputs or complete
parts. The 49-line nominal and 37-line state owners each have their own file.
Count Wide parts/writer, table/catalog consumers and other aggregate states
are next; broader recursive/layout types, general MV/projections and arbitrary
schema writing remain open. Overall modularization is unfinished and memory/
performance stays deferred. Fresh source `095fae58` is unbuilt and separate
from the executed stock build `d9bcb5ab`. Exact boundary, roster, evidence,
decay and continuation:
[AGGREGATE_COUNT_FRONTIER.md](AGGREGATE_COUNT_FRONTIER.md).

Latest architecture checkpoint (R1, 2026-10-05): staged scalar/nullable numeric
Array validation now has one private stateless 106-line class/file. Both
private writer signatures and public calls remain unchanged; the retained
writer remainder is byte-identical to `7251c05`, with only three helper-call
substitutions in the moved bodies and one loader require. Root passes 225
DEBUG and 225 RELEASE examples across 25 selected specs, zero failures/errors/
pending and actual child/guard exit 0. An executed comparison-bypass control
fails both negative mark-readback assertions; exact restoration, input-hash
reconciliation, formatting and diff checks pass. Scoped verdict: ROBUST for
this ownership move, not new type/runtime or performance qualification.
Writer/reader/table/offline facades were 25,662/16,284/7,222/1,560 lines;
overall decomposition is unfinished. The W175 AggregateFunction admission
RED spec was excluded from R1; its later qualification is recorded above.
Fresh source `095fae58` is separately cloned, clean/shallow and unbuilt;
source comparison is not a new stock-runtime certificate. Memory/performance
remains deferred. Scope, rosters, commands and decay:
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md#active-architecture-cleanup--r1).

Previous capability checkpoint (W174, 2026-10-05): W173's explicit flattened
`Nested` profile now has typed table and separate offline DDL-bound consumers.
The caller-bound UInt64 key and nominal root/type are validated across every
selected part, including group-only and key-only selection. Full/window scans,
bounded owned column `.values` and conservative UInt64-PK candidate granules
reuse existing kernels; legacy numeric scans explicitly refuse the bound view.
Ordinary unbound APIs and W173's paired part writer are unchanged. Exact
two-column MergeTree DDL admission is not implicit Nested provenance or proof
of server Active state; concurrent rewrites and general schema writing are not
qualified.
Root passes 212 DEBUG and 212 RELEASE examples across the same 37 unique specs,
zero failures/errors/pending and actual child/guard exit 0. The independent
literal consumer oracle checks 255 values/metadata/window/candidate relations
on the unchanged 23-file stock-authored part. A one-field numeric control first
fails before the entry guard is added; ordinary numeric and contextual typed
positive controls pass afterward. A seeded expected-key bypass fails the
unchanged assertion and exact source restoration passes. Scoped verdict:
ROBUST within the explicit consumer boundary and finite three-leaf stock
witness, not every leaf/layout product. No new native writer run is counted.
The 57/46-line context/DDL owners each have their own file; physical parsing
and materialization remain with existing owners. Reader/writer/table/offline
facades remain 16,284/25,705/7,222/4,049 lines; overall architecture cleanup is
unfinished. Implicit discovery, specialized Nested products, broader JSON/
Dynamic/Variant layouts, AggregateFunction states, broader SAF, general MV/
projection execution/storage and arbitrary-schema writing remain open.
Memory/performance stays deferred. Fresh source `e9b645ed` is clean/shallow/
unbuilt; the stock fixture was authored by separately pinned build `d9bcb5ab`.
Exact scope, commands, evidence and decay:
[FLATTENED_NESTED_CONSUMERS_FRONTIER.md](FLATTENED_NESTED_CONSUMERS_FRONTIER.md).

Previous capability checkpoint (W173, 2026-10-05): explicit flattened `Nested`
part reading/writing is paired for one UInt64 key and one group of direct
scalar/Nullable leaves in Wide/LZ4. The caller supplies the root and nominal
type; exact physical sibling order and shared size0 references are validated
before constructing an in-memory view. PK-only opening validates the full
group envelope and key/root mark axes; ordinary readers are not widened.
The existing ragged codecs, bounded preflight, staged semantic readback and
exclusive publication are reused. This is not implicit Nested provenance,
arbitrary-table admission or a concurrent-rewrite snapshot guarantee.
Root passes 99 DEBUG and 99 RELEASE examples across 24 focused specs, zero
failures/errors/pending and actual child/guard exit 0. The pinned stock
runtime accepts the stock control, independent library base and CHECK-valid
value mutant through ATTACH/CHECK. Root independently reconciles 66 actual
native statuses, 50 exact sibling/reconstructed binary windows and three
CHECK results. The unchanged unflattened mode also passes: 41 statuses,
25 binary windows and three CHECK results. A seeded key/root axis bypass
fails the unchanged guard; exact source restoration passes. Scoped verdict:
ROBUST for this declared part profile, with a finite three-leaf native witness,
not every inherited leaf/layout product. All-empty element marks and an empty
first mark followed by a nonempty mark retain library-only evidence.
One 249-line storage-plan owner keeps flattened metadata policy separate;
reader/writer/table facades remain 16,284/25,705/7,175 lines. Overall
modularization is unfinished. Explicit table/offline group-context mapping is
next; general JSON/Dynamic/Variant products, AggregateFunction states, broader
SAF, general MV/projection execution/storage and arbitrary-schema complete-part/
table writing remain open. Memory/performance stays deferred. Fresh source
`e9b645ed` is clean, shallow and unbuilt; executed stock is separately pinned
to `d9bcb5ab`. Exact scope, commands, evidence and decay:
[FLATTENED_NESTED_STORAGE_FRONTIER.md](FLATTENED_NESTED_STORAGE_FRONTIER.md).

Previous capability checkpoint (W172, 2026-10-05): nominal `Nested(...)` is
paired through the reusable binary descriptor, known-type row/envelope,
ordinary logical bulk and physical-name APIs. Exact field metadata and the
implicit named-Tuple child stay distinct from Array(Tuple); synthetic graph
nodes/edges share descriptor and envelope limits. Both String profiles,
ordinary recursive Nested/Array/Tuple/Map products, hidden Nullable Tuple
defaults and nonzero/empty mark windows have library coverage. Products
combining Nested with LC/Variant/Dynamic bulk remain explicitly refused,
including actual Nested Dynamic rosters in both directions. The bounded
W171 complete-part writer profile is unchanged.
Root passes 286 DEBUG and 286 RELEASE examples across 39 focused specs,
zero failures/errors/pending and actual child/guard exit 0. Root reconciles
nine pinned stock processes, six exact native input/output buffers and two
distinct descriptors against library-authored bytes and decoded values.
Six stock-created payload lanes, K+1 offsets and four mark windows match.
A seeded synthetic-node budget bypass fails an unchanged assertion; exact
restoration passes. Scoped verdict: ROBUST within the ordinary logical
profile and finite three-leaf native witnesses, not every native child/layout
product. Entirely empty marks and recursive products retain library-only
evidence. Flattened shared Nested offsets remain open.
The 34-line invariant owner has its own file; existing leaf/carrier codecs
are reused. Reader/writer/table facades stay 16,221/25,676/7,175 lines;
overall modularization is unfinished. JSON/Dynamic/Variant layout widening,
AggregateFunction states, broader SAF, general MV/projection execution/storage
and arbitrary-schema complete-part/table writing remain open. Memory and
performance stay deferred. Fresh source `e9b645ed` is clean, shallow and
unbuilt; executed stock remains separately pinned to `d9bcb5ab`.
Exact commands, scope, evidence and decay:
[NESTED_BINARY_FRONTIER.md](NESTED_BINARY_FRONTIER.md).

Previous capability checkpoint (W171, 2026-10-05): nominal unflattened
`Nested(...)` is paired for one sorted UInt64 key and one payload in Wide/LZ4
parts. The inherited named recursive Tuple/scalar-leaf profile reuses the
existing ragged physical reader/writer; exact Nested identity is retained
instead of presenting it as Array(Tuple). Explicit part reader/writer,
table full/window batches and offline column `.values` are available.
Array(Tuple)-only and scalar Tuple accessors remain separate. One aggregate
source/depth/node budget includes the implicit Array/Tuple nodes; existing
row/element/logical-byte limits, child axes and staged exclusive publication
remain enforced.
Root passes 86 DEBUG and 86 RELEASE examples across 22 focused specs, with
zero failures/errors/pending. The stock-only source law captures all three
Nested flatten=0/1 and Array(Tuple) profiles; actual public paired admission
remains flatten=0 only. Stock ATTACH/CHECK accepts the independently authored
library base and CHECK-valid value mutant, plus a stock control; root
independently reconciles 41 native statuses and 25 exact binary windows.
Actual pre-fix nominal-consumer RED and seeded nominal/value staged-comparison
failures qualify the refusal gates. Scoped verdict: ROBUST within the finite
three-leaf whole-part witness, not every inherited schema/profile product.
Empty rows have native evidence; entirely empty marks/children have library
spec evidence only. Flattened shared-offset groups and general Nested logical
binary descriptor/value/bulk support remain open.
The nominal plan and metadata profile each have their own 30/64-line file;
the explicit reader seam is a 58-line extension. They reuse the existing
physical kernel rather than adding per-child classes. Reader/writer/table
facades remain 16,221/25,676/7,175 lines: overall architecture cleanup is
unfinished. The next neutral candidate remains Array-numeric staged validation.
General JSON/Dynamic/Variant profiles, AggregateFunction states, broader SAF,
general MV/projection execution/storage and arbitrary-schema table writing
remain open; memory/performance is deferred. Fresh source `e9b645ed` remains
clean, shallow and unbuilt, distinct from executed stock build `d9bcb5ab`.
Exact scope, commands, evidence and decay:
[NESTED_STORAGE_FRONTIER.md](NESTED_STORAGE_FRONTIER.md).

Previous capability checkpoint (W170, 2026-10-05): canonical unary, non-parametric
SimpleAggregateFunction(any/anyLast/min/max, temporal leaf) is paired across
descriptor/value/bulk/physical codecs, explicit scalar/outer-Nullable Wide
writers/readers, table batches/windows and offline column `.values`.
The six families are Date, Date32, DateTime, DateTime64, Time and Time64;
function, exact leaf/scale/timezone token, signed raw carrier and shape remain
nominal. Ordinary temporal/primitive accessors and inferred writers stay
closed to SAF. The other five canonical functions refuse temporal children
under an independently measured stock construction law, not width inference.
Scales 0..9 and the inherited bounded timezone grammar are admitted; native
witnesses cover 36 finite leaf forms, four functions and two shapes (288
profiles), not every timezone/layout. This is raw stored-value access, not
calendar conversion or aggregation execution.
Root passes 503 DEBUG and 503 RELEASE examples in three disjoint groups per
mode (43 unique specs), plus two actual native examples. All positive
children/guards exit 0 with zero failures/errors/pending. Stock accepts all
288 independently library-authored complete parts through ATTACH/CHECK;
864 literal full/middle/empty RowBinary windows and all 289 native descriptors
match. Three CHECK-valid timezone/scale/value mutants fail the unchanged
original oracle. Independent native reconciliation matches 10,360 checks over
322 raw processes; the separate construction law reconciles 650 checks over
368 processes (288 accepted descriptors, 360 classified refusals and two
forbidden-Time-timezone controls). Root independently reconciles final gate
rosters/logs and all 358 current source/spec/support/page/script inputs.
Separate scalar/Nullable staged-comparison bypasses each fail as intended;
exact restoration passes five runtime examples. Scoped hostile verdict:
ROBUST within this canonical logical stored-value profile. Size/presence
checks do not certify content hashes; canonical bytes under NULL and
whole-scan atomicity are not claimed.
Shared temporal leaf, storage-plan and private stateless staged-validator
owners have separate 108/140/167-line files. Reader/writer/table facades remain
16,174/25,647/7,152 lines; overall architecture cleanup is unfinished. The
next bounded neutral extraction candidate is the Array-numeric validator
cohort. Broader SAF products, AggregateFunction states, shared Nested offsets,
additional JSON/Dynamic/Variant layouts and general MV/projections remain
open; memory/performance stays deferred. Fresh source `e9b645ed` is clean,
shallow and unbuilt; executed stock remains separately pinned to `d9bcb5ab`.
Exact scope, commands, evidence and decay:
[SIMPLE_AGGREGATE_TEMPORAL_FRONTIER.md](SIMPLE_AGGREGATE_TEMPORAL_FRONTIER.md).

Previous capability checkpoint (W169, 2026-10-05): canonical unary, non-parametric
SimpleAggregateFunction with Decimal32/64/128/256 storage is paired through
descriptor/value/bulk/physical codecs, explicit scalar/outer-Nullable Wide
writers/readers, table batches/windows and offline column `.values`.
Original precision/scale, carrier, function and shape remain exact; ordinary
Decimal/primitive accessors and inferred writer admission stay closed to SAF.
Any/anyLast/min/max/sumWithOverflow admit all four carriers; sum admits only
Decimal128/256. The API accepts canonical P=1..76, S=0..P; native witnesses
cover 23 finite P/S coordinates at width/precision boundaries, not every P/S.
Root passes 206 DEBUG and 206 affected RELEASE examples in three disjoint
groups per mode (33 unique specs), plus two actual native examples. All
positive children/guards exit 0 with zero failures/errors/pending. Stock
ATTACH/CHECK accepts all 254 independently library-authored complete parts;
762 literal full/middle/empty RowBinary windows and all 255 native descriptors
match. Three CHECK-valid nominal/value mutants fail the original oracle.
Independent root reconciliation matches 7,778 checks over 2,319 raw statuses,
and all 344 final source/spec/support/page/script inputs match current files.
Separate scalar/Nullable staged-comparison bypasses each fail as intended;
exact restoration passes six runtime examples. Scoped hostile verdict:
ROBUST within this canonical stored-value profile, not aggregation execution.
Raw signed coefficients retain their complete carrier bits; no text-domain
10^P magnitude guarantee or canonical bytes beneath NULL is claimed.
The Decimal plan and private staged validator have separate 119/171-line
owner files. At W169 the reader/writer/table facades were 16,134/25,536/7,095
lines; overall architecture cleanup, temporal/broader SAF profiles,
AggregateFunction states, shared Nested offsets, additional JSON/Dynamic
layouts and general MV/projections remained open. Memory/performance remains
deferred. Fresh source
`e9b645ed` is clean, shallow and unbuilt; executed stock is separately pinned
to `d9bcb5ab`. Exact scope, commands, evidence and decay:
[SIMPLE_AGGREGATE_DECIMAL_FRONTIER.md](SIMPLE_AGGREGATE_DECIMAL_FRONTIER.md).

Previous capability checkpoint (W168, 2026-10-05): canonical unary, non-parametric
SimpleAggregateFunction(any/anyLast/min/max, String/FixedString(N)) is paired
through descriptor/value/bulk codecs, public scalar/outer-Nullable Wide-part
writer/reader, table batches/windows and offline column `.values`. Exact
function, child width and outer shape remain nominal; ordinary text accessors
and inferred writer admission do not widen. Library FixedString width is
1..65536; finite stock whole-part qualification covers String and widths
1, 3, 130 across all four functions and both shapes, not every width/layout.
Root passes 290 DEBUG and 290 affected RELEASE examples in four disjoint
groups per mode (33 unique specs), plus two actual native-fixture examples.
All counted gates have zero failures/errors/pending and actual child/guard
exit 0. Stock accepts 32 independently library-authored complete parts through
ATTACH/CHECK; root recomputes 216 literal checks and three CHECK-valid negative
controls without importing the worker oracle. Four additional complete String
parts establish all-empty/all-NULL EOF zero and nonzero trailing-empty marks
against stock, with 24 independent profile literal checks. All 341 final
source/spec/support/page/script inputs reconcile with current files.
An intentionally bypassed staged-value comparison fails; exact restoration
passes. Scoped hostile verdict: ROBUST within this stored-value profile.
Staged certification checks visible semantics, marks/metadata and raw lengths,
not content hashes or canonical bytes beneath NULL. Numeric SAF admission is
unchanged; at that checkpoint Decimal/temporal SAF, other functions and broader
products remained open.
The new text storage-plan and staged-validator owners each have their own file;
reader/writer/table facades are still 16,017/25,377/7,015 lines. Architecture
cleanup, remaining paired types and general MV/projections remain open.
Memory/performance stays deferred. Source `e9b645ed` is a clean unbuilt shallow
checkout, separate from executed stock build `d9bcb5ab`. Scope, exact commands,
evidence and decay:
[SIMPLE_AGGREGATE_TEXT_FRONTIER.md](SIMPLE_AGGREGATE_TEXT_FRONTIER.md).

Latest behavior-preserving architecture checkpoint (W167, 2026-10-05): scalar and outer-Nullable
FixedString staged validation now belongs to one private, stateless 127-line
`StagedFixedStringPartValidator` class in its own file. Both private facade
signatures, public call sites, direct virtual WidePart readbacks, exact width,
NULL-map, zero-padding and index checks retain their existing order.
The complete retained writer remainder is byte-identical to `061db28` after
excluding the two sealed definitions; moved bodies are exact after only
the declared synchronous callback substitutions. I/O, staging, metadata,
checksums and publication/cleanup remain with their existing owners.
Root passes 147 DEBUG and 147 affected RELEASE examples (15 unique specs per
mode, two disjoint groups), all with zero failures/errors/pending and actual
child/guard exit 0. Logs, rosters and all 317 current source/spec/support/page
inputs independently reconcile. A temporary comparison-loop bypass produces
two intended trace failures; exact restoration passes. Scoped hostile verdict:
ROBUST within this ownership move. Format/diff checks pass; no new type/API,
native-format, crash recovery or performance claim is admitted.
Reader/writer/table facades remain 15,845/25,241/6,911 lines. The larger
architecture refactor, remaining type/layout products and general MV/projection
support remain open; memory/performance stays deferred. Exact scope, commands,
consumer inventory and refresh conditions:
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous architecture checkpoint (W165, 2026-10-05): scalar and Nullable(String)
staged validation now belongs to one private, stateless 100-line
`StagedTypedStringPartValidator` class in its own file. Same-signature facade
entry points, direct virtual WidePart readbacks, exact nominal guards, mark
comparisons and primary-index checks retain their existing order. The complete
writer remainder is byte-identical to `74c53b1` after excluding the two sealed
method definitions; moved bodies are exact after the three declared callback
substitutions. Staging, I/O ownership, metadata/checksums and publication/cleanup
remain with their existing owners. No new type/API/layout is admitted.
Root passes 44 DEBUG and 189 affected RELEASE examples (16 unique RELEASE
specs, three disjoint groups), all with zero failures/errors/pending and
actual child/guard exit 0. Independent reconciliation matches all 316 current
source/spec/support inputs. Temporary readback and comparison bypasses each
produce two intended trace failures; exact restoration passes. One initially
invalid type-guard fixture was corrected to use valid opposite profiles;
its failed candidate is not counted as positive or seeded-control evidence.
Scoped hostile verdict: ROBUST for this exact behavior-preserving ownership
move and its affected writer/table/MV/projection/catalog consumers. No new
stock or benchmark run was performed. At W165 the reader/writer/table facades
remain 15,845/25,313/6,911 lines; the overall architecture cleanup remains open.
Remaining paired types and general MV/projection support are unchanged;
memory/performance stays deferred. Scope, commands, inventory and decay:
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous capability checkpoint (W164, 2026-10-05): the five remaining raw numeric
SimpleAggregateFunction carriers are paired in the finite canonical-function
matrix: UInt128, Int128, UInt256, Int256 and BFloat16. This adds 41 scalar pairs /
82 with outer Nullable; the combined admitted matrix is 118 scalar pairs /
236 scalar-and-Nullable profiles. Exact function, child carrier and outer shape
survive the descriptor, value/bulk/physical, public Wide writer/reader,
table-window/batch and offline column-value paths. BFloat16 sum and bitwise
functions remain refused. Ordinary primitive accessors and inferred typed-writer
admission do not silently widen; exact SAF preflight is separate from inference.
Root passes 60 focused DEBUG and 873 affected RELEASE examples (82 unique specs,
eleven disjoint groups), plus two actual native-fixture examples. All final
counted gates have zero failures/errors/pending and actual child/guard exit 0.
Pinned stock ATTACH/CHECK accepts all 82 newly library-authored complete parts.
Root independently recomputes 246 library and three native literal RowBinary
windows, 83 native type descriptors and two CHECK-valid negative controls.
The 1,121 source/spec/script inputs reconcile with the final code. An exact
reader-carrier bypass yields four expected failures; restoration passes.
The earlier inferred-writer regression was fixed without revising its legacy
refusal tests. Scoped hostile verdict: ROBUST within this finite stored-value
profile, not aggregation execution or all SimpleAggregateFunction types.
The separate shallow source checkout is clean at `41b7bd50` and unbuilt;
executed stock build remains separately pinned at `d9bcb5ab`.
At W164 the reader/writer/table facades have 15,845/25,362/6,911 lines;
overall architecture cleanup, additional type/layout profiles and general
MV/projection coverage remain open. Memory/performance stays deferred.
Exact evidence, inventory and decay conditions:
[SIMPLE_AGGREGATE_EXTENDED_NUMERIC_FRONTIER.md](SIMPLE_AGGREGATE_EXTENDED_NUMERIC_FRONTIER.md).

Previous capability checkpoint (W163, 2026-10-04 local / 2026-10-05 UTC):
the numeric SimpleAggregateFunction paired frontier is VERIFIED within its
finite stored-value profile. Ten standard carriers now retain
exact canonical function/carrier/shape identity through descriptors, values,
bulk/physical codecs, scalar/outer Nullable public part writers/readers,
table batches/windows and offline column values. The finite ClickHouse law
admits 77 scalar pairs, 154 including outer Nullable; invalid narrow `sum`
and floating bitwise pairs are not silently converted.
Root passes 62 focused DEBUG and 785 affected RELEASE examples (68 unique
specs in nine disjoint groups), with zero failures/errors/pending and exit 0.
Two additional native-fixture examples pass. Actual log summaries, membership
and all 738 source/spec/script inputs reconcile with the final code; separate
scalar/Nullable carrier bypasses each fail and exact restoration passes.
Pinned stock accepts all 154 independently library-authored complete parts
through ATTACH/CHECK. Root separately confirms 462 literal library RowBinary
windows, three native windows, all 155 native binary type descriptors and
two CHECK-valid nominal/value mutants rejected by the unchanged oracle.
Scoped hostile verdict: ROBUST within this finite matrix. Fresh shallow source
`41b7bd50` is unbuilt, distinct from executed pinned stock build `d9bcb5ab`.
Raw wide integers, BFloat16, additional functions/carriers, inner Nullable
children and broader wrapper/layout products remain separate. This is
stored-value interoperability, not aggregation execution. It reuses the
existing cohesive owners rather than adding a class per function/type pair.
The current reader/writer/table facades have 15,829/25,288/6,901 lines;
overall architecture cleanup, general MV/projections and all-type completion
remain open. Memory/performance stays deferred. Exact evidence and exclusions:
[SIMPLE_AGGREGATE_NUMERIC_FRONTIER.md](SIMPLE_AGGREGATE_NUMERIC_FRONTIER.md).

Previous architecture checkpoint (W162 at `c0d4c51`, 2026-10-04 local / 2026-10-05 UTC):
scalar and nullable typed-numeric staged validation now has one private,
stateless `StagedTypedNumericPartValidator` owner in its own 150-line file.
Same-signature facade entry points and shared helpers retain semantic-reader
dispatch, bit-exact comparison, canonical Bool guards and validation order.
Scalar primary-index validation remains inline; nullable validation calls the
existing shared helper. The writer remainder is byte-identical to `acae96b`
after excluding the two sealed method definitions, and the moved bodies are
exact after the declared callback substitutions.
Root passes 9 DEBUG and 179 RELEASE examples (27 unique RELEASE specs in five
disjoint groups), with actual exit 0 and zero failures/errors/pending.
A temporary selector bypass produces six failures; exact restoration passes.
All 324 final source/spec/support inputs reconcile with the executed gates.
Scoped hostile verdict: ROBUST for this behavior-preserving ownership move.
The reader/writer/table facades remain 15,798/25,247/6,852 lines; this is not
completion of the architecture cleanup. No new type, API, physical layout,
native compatibility or performance claim is admitted by this extraction.
Exact scope, commands, evidence and refresh conditions:
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous capability checkpoint (W161 at `acae96b`, 2026-10-04 local /
2026-10-05 UTC): W161 pairs
nine canonical unary, non-parametric `SimpleAggregateFunction` identities with
exact UInt64 storage: any, anyLast, min, max, sum, sumWithOverflow, groupBitAnd,
groupBitOr and groupBitXor. The descriptor/value/bulk/physical codecs and
scalar/outer Nullable public Wide-part writer/reader, table windows/batches
and offline column values retain nominal identity; primitive UInt64 APIs do
not silently accept the wrapper. This is stored-value compatibility, not
aggregate execution or AggregatingMergeTree lifecycle support.
Root passes 31 focused DEBUG examples (six unique specs) and 748 affected
RELEASE examples (64 unique specs, eight disjoint groups), all counted groups
with exit 0 and zero failures/errors/pending. Root independently reconciles
actual logs, membership and all 360 then-current source/spec inputs. The
incomplete aggregate attempt is not counted; its final eighth group passes separately.
The opt-in stock reader executes two additional actual native-fixture examples.
Pinned stock qualification passes a native-authored nineteen-column Wide/LZ4
source, eighteen library-authored scalar/Nullable complete parts, actual
ATTACH/CHECK, exact types and 54 literal full/middle/empty RowBinary windows.
Two additional CHECK-valid mutant copies are rejected by the unchanged oracle:
metadata-only min-to-max identity drift and a first-value 0-to-1 change.
Root independently checks native output bytes and confirms the type mutant
changes only columns.txt. All 363 native source/spec/script inputs match the
final gate state. Scoped hostile verdict: ROBUST for this finite profile only.
Three cohesive new owners have separate files, while the reader/writer/table
facades at W161 remain 15,798/25,316/6,852 lines. The subsequent behavior-neutral
W162 staged-validator extraction is recorded above. Fresh clean shallow source
`41b7bd50` is unbuilt and distinct from executed stock build `d9bcb5ab`. Wider type/layout products,
general MV/projections and architecture cleanup remain open; memory/performance
work stays deferred. Exact scope, inventory, commands and refresh conditions:
[SIMPLE_AGGREGATE_FRONTIER.md](SIMPLE_AGGREGATE_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W160 pairs all eleven exact
`Interval` kinds in the general descriptor/value/bulk/physical codecs and
scalar/Nullable public Wide-part readers and writers. Kind identity remains
distinct from primitive Int64 and from other same-width Interval kinds.
`WidePartTable` batches/windows and offline catalog column `.values` share
that admission; Object/JSON Interval fields and actual arms remain refused.
Root passes 31 focused DEBUG examples (six unique specs) and 701 affected
RELEASE examples (57 unique specs, eight disjoint groups), all with zero
failures/errors/pending and exit 0. Root independently reconciles log counts,
membership and current source/spec hashes. These are affected gates, not a
fresh complete-inventory run or a performance measurement.
Pinned-stock qualification passes a native-authored all-kind Wide/LZ4 table,
22 independently library-authored complete parts, actual ATTACH/CHECK, exact
types and independent full/middle/empty RowBinary comparisons. Two CHECK-valid
mutants fail the unchanged original oracle: a metadata-only Second-to-Month
change with identical count bytes, and a one-count value change. Direct
zero-mark reads retain BoundsError; empty SQL/table windows are separate
contracts. Scoped hostile verdict: ROBUST for this finite scalar/Nullable
profile. Generic container/LC codec evidence does not qualify all public
whole-part products, Compact layouts or per-column serializer versions.
Three cohesive Interval owners have separate files, but the large facades
remain; the next staged-validator extraction is only proposed. Fresh shallow
source `41b7bd50` is unbuilt and separate from executable build `d9bcb5ab`.
Broader type/layout products, MV/projections and overall modularization remain
open, with performance deferred. Exact scope, commands, inventory and refresh
conditions are in [INTERVAL_FRONTIER.md](INTERVAL_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W159 extends declared Object/JSON
Dynamic to explicit recursive Array/Tuple/Map sites, with paired codec,
statistics, physical binding and public complete-part reading/writing. Site
rosters are explicit and exact; actual arms and SharedVariant spills retain
the narrower Object arm domain and true Object depth. Each typed field keeps
its first parsed site plan and per-site statistics offsets. Full metadata,
BASIC headers and K+1 grids are checked before full/middle/zero body selection.
Borrowed budgets cover recursive selected-value work and metadata-name copies;
logical budget evidence is not an allocator-RSS certificate.
Root passes 127 focused DEBUG examples (22 unique specs, three disjoint groups)
and 572 affected RELEASE examples (77 unique specs, ten disjoint groups), all
with zero failures/errors/pending and exit 0. Current source/spec hashes match
both gate manifests. Two temporary depth/name-work guard bypasses fail their
intended assertions; source hashes match exactly after restoration. Formatter,
shell/Ruby syntax and hygiene pass. These are affected gates, not a fresh
complete-inventory run or performance measurement.
Pinned-stock qualification passes stock-authored and independently
library-authored complete Wide parts, actual ATTACH/CHECK, explicit per-site
metadata/rosters and independent full/middle literal/type queries. A CHECK-valid
42-to-43 mutant fails the unchanged original value oracle. This native profile
is declared Array/Tuple/Map/direct Dynamic with Int64/String actual rosters,
String/Bool spills, empty collections and NULL, single-stream/BASIC,
Dynamic V3/Object V3 MAP, six rows and three real plus one terminal mark.
Legal Nullable/Tuple, Variant/Array, LC siblings, cap 0 and other actual arms
have spec evidence here, not new general native-product qualification.
Scoped hostile verdict: ROBUST for this slice. Broader JSON/type/layout
products, MV/projections and overall modularization remain open; performance
stays deferred. Source snapshot `895d13ea` is still separate from executable
build `d9bcb5ab`. Exact scope, evidence and refresh conditions are in
[OBJECT_RECURSIVE_DYNAMIC_FRONTIER.md](OBJECT_RECURSIVE_DYNAMIC_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W158 adds paired direct declared
`Dynamic` paths to bounded Object/JSON plans, whole-part writing and public
file/column/table reading. Each path has an explicit actual roster; equal
nominal caps may retain different rosters. The file reader retains the first
validated child plan and exact statistics boundary, validates full metadata
and K+1 grids before selected bodies, and refuses shared-path collisions.
Supplied stale child statistics are omitted, not republished. Callers must
select BASIC explicitly (`mode: 0_u64`); legacy inferred defaults are unchanged.
Root passes 103 focused DEBUG examples (19 unique specs, three disjoint groups)
and 272 affected RELEASE examples (43 unique specs, six disjoint groups), all
with zero failures/errors/pending and exit 0. Root independently reconciles
current source/spec hashes, formatter/syntax/hygiene and a collision-guard
bypass that fails its intended assertion. These are affected gates, not a
new complete-inventory run or performance measurement.
Fresh pinned-stock qualification passes both a stock-authored part and
independently library-authored complete parts, actual ATTACH/CHECK and literal
full/middle/type/shared-arm checks. A CHECK-valid 42-to-43 part fails the same
original literal oracle. The finite native profile is one direct
`Dynamic(max_types=1)` path, Int64 and a shared `Array(Nullable(Int64))` spill,
Wide/single-stream/BASIC/Dynamic V3/Object V3 MAP. Multiple per-path rosters,
NULL, cap 0 and unused arms have spec evidence only here. Scoped hostile verdict:
ROBUST for this slice, not arbitrary JSON/Dynamic compatibility. The source
snapshot `895d13ea` remains separate from executable build `d9bcb5ab`.
Recursive Dynamic, broader physical/type products, MV/projections, overall
modularization and later performance work remain open. Exact boundary,
commands, inventory and refresh conditions are in
[OBJECT_DECLARED_DYNAMIC_FRONTIER.md](OBJECT_DECLARED_DYNAMIC_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W157 retains each validated Dynamic
site's relative statistics-flag offset in `BinaryDynamicBulkPlan`, captured
during the existing writer/parser pass under its shared budget. The strict
getter distinguishes the per-site boundary from EOF and cumulative dry-write
positions; raw structure envelopes do not certify supplied offsets. Root
passes 90 focused DEBUG examples (17 unique specs, two disjoint groups) and
246 affected RELEASE examples (37 unique specs, four disjoint groups), and
2,590 complete-inventory examples (408 unique specs, 41 disjoint non-release
groups with `--no-debug`), all with zero failures/errors/pending and exit 0.
Root independently reconciles observed logs/counts, inventory and current
source/spec hashes; formatter and hygiene pass. Scoped hostile verdict:
ROBUST for retained offsets and the finite stock fixture only.
A read-only check over five original W156 stock metadata streams
passes literal bytes/rosters/names/hashes, paired offsets and three real plus
one terminal mark. Independent Ruby decoding confirms the native mark triples;
two scratch-only wrong-offset controls fail their intended assertions. This
is finite retained-fixture evidence, not a new server run or complete-part
qualification. The refreshed comparison source is `895d13ea` (unbuilt;
DataTypes/Serializations match the previous `db9010c9` snapshot); the separately
pinned stock producer remains build `d9bcb5ab`. Typed Object Dynamic, broader
MV/projection coverage, overall modularization and performance remain open.
The getter is not a provenance-certifying envelope; Object integration must
bind its exact stream and preserve the first parse result. Scope and refresh
conditions are in
[DYNAMIC_STATISTICS_OFFSETS_FRONTIER.md](DYNAMIC_STATISTICS_OFFSETS_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W156 adds an explicit
`BinaryDynamicBulkPhysicalPlan` for prepared per-occurrence actual rosters.
It separates structure/data names and data-prefix ownership, preserves
recursive Array levels and LC stop-site accounting, and refuses physical
collisions and mismatched shared-context limits. Default no-roster consumers
remain closed. Final focused DEBUG passes 109 examples (18 unique specs,
two disjoint groups) and affected RELEASE passes 567 examples (83 unique specs,
nine disjoint groups), plus 2,582 complete-inventory examples (406 unique specs,
41 disjoint non-release groups with `--no-debug`), all with zero
failures/errors/pending and exit 0. Root independently reconciles exact
inventory membership, observed counts, guard exits and current source/spec
hashes; formatter, Ruby syntax and hygiene pass. These are test gates, not
performance measurements.
The finite pinned stock fixture passes four typed columns, six rows and three
real marks. All planner-mapped Dynamic files are re-encoded inside borrowed
stock Wide envelopes; library and CHECK-valid 42-to-43 mutant parts actually
ATTACH and pass CHECK. A separate literal Ruby oracle distinguishes the mutant
and verifies nominal/full/middle results. This is single-stream/BASIC/Dynamic V3
native evidence, not other String/LC products or independently authored
complete parts. Two scratch-only wrong-method controls each fail one of six
adversary examples as intended. The new physical owner has one 712-line file;
the 25,202/15,726/6,786-line writer/reader/table facades are unchanged.
Scoped hostile verdict: ROBUST for this explicit physical-binding boundary and
finite stock fixture, not general compatibility or overall goal completion.
Declared Object Dynamic, general complete parts, broader MV/projection support,
overall modularization and performance remain open. The next prerequisite
preserves structure statistics offsets for metadata marks before typed Object
integration. Exact scope, evidence and refresh conditions are in
[DYNAMIC_PHYSICAL_BINDING_FRONTIER.md](DYNAMIC_PHYSICAL_BINDING_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W155 adds paired generic Dynamic
normalized bulk values and complete per-role K+1 mark grids from explicit
occurrence structures. Equal nominal sites keep distinct stored rosters;
ordinary arms and SharedVariant typed envelopes remain separate. Recursive
containers, unused sites, sparse LC schedules and selected windows share one
operation budget. Root passes 120 focused DEBUG examples (16 unique files,
two disjoint groups), 554 affected RELEASE examples (80 unique files, eight
disjoint groups), and 2,569 complete-inventory examples (403 unique files,
41 disjoint non-release groups with `--no-debug`). Every gate has zero
failures/errors/pending and exit zero; root independently reconciles exact
inventory membership, observed results, guard exits and current source/spec
hashes. A finite stock fixture passes four typed columns, six rows, three
marks and seven SQL probes. Its wire-valid 42-to-43 normalized mutation is
accepted by the Crystal decoder and rejected by an independent value oracle,
not CHECKed by ClickHouse. Stock evidence is single-stream/BASIC/Dynamic V3;
other String/LC products have spec evidence only here. New paired owners have
separate files; the actual-roster plan is 1,186 lines and the large facades
remain unchanged. Scoped hostile verdict: ROBUST for normalized values/grids
and retained legacy consumer fences. No new physical binder, declared Object
Dynamic, complete-part, overall architecture or performance qualification
follows. The source snapshot and pinned executable keep separate identities.
Exact boundary, observed gates and refresh conditions are in
[DYNAMIC_BULK_VALUE_FRONTIER.md](DYNAMIC_BULK_VALUE_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W154 adds paired occurrence-specific
Dynamic V3 structure streams and actual-roster/site planning. Equal nominal
Dynamic descriptors can retain different site rosters; empty children and
unused arms retain their own structure prefixes. Ordinary String and implicit
SharedVariant have distinct canonical roles. Root passes 140 focused DEBUG
examples (19 unique files, two serial disjoint groups) and 558 affected RELEASE
examples (79 unique files, eight serial disjoint groups), and 2,539 complete-
inventory examples (398 unique files, 40 serial disjoint non-release groups
with `--no-debug`), all with zero failures/errors/pending. Root independently
reconciles the current inventory paths, source/spec hashes, observed per-group
results and guard exits. These are test gates, not performance measurements.
Seven stock-produced structure streams round-trip byte-exactly, including
two zero-type nested sites. A stock-valid swapped Tuple-site control decodes
but fails the independent literal site/roster check as a semantic mismatch.
One 574-line plan and one 53-line detached-stream owner have separate files;
the large reader/writer/table facades are unchanged. Recursive Dynamic/Variant
metadata no longer suffers blanket refusal, but legacy value/physical/Object
consumers remain closed for it, including empty/zero-window operations.
This is not generic Dynamic bulk values, physical binding, declared Object
Dynamic, complete-part or performance qualification. The source snapshot
and stock executable retain separate identities. Scoped hostile verdict:
ROBUST for metadata/site planning and retained legacy consumer fences only.
Exact boundary, observed
gates and refresh conditions are in
[DYNAMIC_BULK_STRUCTURE_FRONTIER.md](DYNAMIC_BULK_STRUCTURE_FRONTIER.md).
The historical 2,539-example total predates the neutral writer selector
extraction. W155's fresh 403-file complete gate above includes that refactor
and supersedes this inventory count, without widening its compatibility scope.

Previous capability checkpoint (2026-10-04): W153 adds paired generic Dynamic
logical values. Root passes 116 focused DEBUG, 542 affected RELEASE examples
(76 unique files, eight serial disjoint groups), and 2,519 complete-inventory
examples (394 unique files, 40 serial disjoint non-release groups with
`--no-debug`), all with zero failures/errors/pending. Root independently
reconciles the inventory paths, spec hashes and per-group results.
Fourteen owned-value literals
and four independent stock SQL values pass paired nominal-child/value/byte
checks; a stock-valid 42-to-43 mutation fails specifically as a semantic
mismatch. One private 42-line `BinaryDynamicEnvelope` owns framing and shares
the recursive context with the generic dispatcher. Stored/bulk/Object Dynamic
fences remain load-bearing; existing standalone Dynamic profiles are unchanged.
The source audit rejected a proposed ordinary nested Nothing relaxation before
implementation. Scoped hostile verdict: ROBUST for this logical transition
and retained consumer fences, not new physical storage or full compatibility.
No performance work is reopened. Exact boundary and gates are
in [DYNAMIC_VALUE_KERNEL_FRONTIER.md](DYNAMIC_VALUE_KERNEL_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W152 adds paired immutable nominal
`Dynamic(max_types=N)` descriptors for caps 0..254, preserving the cap in
canonical identity and encoding it as `0x2B` plus one byte. Legal recursive
descriptor parents are admitted; at that checkpoint generic Dynamic values,
bulk/physical lanes and declared Object Dynamic remain refused, including empty/NULL/cache-hit
paths. Existing standalone Dynamic support is unchanged. Root passes 123
focused DEBUG examples, 773 affected RELEASE examples (134 unique files in
six serial groups) plus a separate six-example metadata RELEASE regression,
and 2,500 complete-inventory examples (391 unique files in 28 serial disjoint
non-release groups, all with `--no-debug`). Every gate has zero
failures/errors/pending. These are test results, not runtime performance.
A separate literal Ruby/stock oracle qualifies all 255 normal caps and four
finite recursive wrappers from library-generated headers, including actual
input type inference and a valid changed-cap control. Its row body is borrowed
from stock: no Dynamic-value or new part-writer qualification follows. The
local factory-profile refusal of cap 255 is distinguished from upstream's
unchecked raw decoder. Scoped hostile verdict: ROBUST for this descriptor
transition, with the partial/no-op LC-helper limitation explicitly retained.
Exact source/runtime identities, executed gates and next value-kernel frontier
are in [DYNAMIC_DESCRIPTOR_FRONTIER.md](DYNAMIC_DESCRIPTOR_FRONTIER.md).

Previous capability checkpoint (2026-10-04): W151 admits canonical declared
Variant fields in the bounded normalized Object/JSON writer and its public
file/column/table/catalog readers, including legal recursive containers and
eligible LC-bearing arms. A separate 275-line `BinaryBulkPhysicalPrefixAdapter`
owns BASIC physical prefixes and mark rebasing. Root passes 109 focused DEBUG,
756 affected RELEASE examples (131 unique files in six serial groups), and
2,477 complete-inventory examples (387 unique files in 27 successful serial,
disjoint non-release groups). The inventory uses mixed debug-symbol flags;
legacy generic compilation required a 12-GiB guard for some groups. These
are compiler/test results, not runtime memory or performance measurements.
Two stock parts and four independently library-owned parts pass literal
full/middle values, nominal types and actual CHECK; all four library parts
actually ATTACH. Seven declared witnesses cross both String profiles and the
existing Dynamic modes, with typed Variant restricted to BASIC. An independent
Ruby oracle runs 74 fresh queries and rejects a CHECK-valid changed-value part.
Typed COMPACT Variant is a separately tested refusal, not positive admission.
Scoped hostile verdict: ROBUST. Exact gates, source/runtime identities,
zero-window semantics and residual limits are sealed in
[OBJECT_DECLARED_VARIANT_FRONTIER.md](OBJECT_DECLARED_VARIANT_FRONTIER.md).

Current architecture checkpoint (2026-10-04): Object column physical lane
binding belongs to one private stateless 178-line `LaneBinder` class/file.
The column facade is 123 lines, down from 278; same-signature private delegates
preserve the original prefix-before-binding dispatch and shared operation
budget. Statistics/codec/transport orchestration and buffer lifetimes stay
unchanged. Root passes 23 baseline and post-extraction examples, then all 94
affected examples in each of DEBUG and RELEASE (16 unique files, two serial
disjoint groups per mode), with zero failures/errors/pending and four guard
exits 0. Exact moved-body/facade/loader comparison, final source/spec hash
reconciliation, private visibility, formatting and hygiene pass. A seeded
direct-owner bypass loses the facade trace and fails its intended assertion;
root restores it before final gates. Scoped hostile verdict: ROBUST for this
neutral ownership move only. The general writer/reader/table remain
25,202/15,726/6,786 lines; overall modularization is still open. No new declared
Dynamic, complete-part, native oracle, full-inventory or performance
qualification follows. W158 declared Object Dynamic is the capability return
point; exact scope and refresh conditions are in
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous architecture checkpoint (2026-10-04): the writer's scalar/nullable
typed staged-readback selectors belong to one private stateless 289-line
`TypedMarkReadback` class/file. Same-signature private facade wrappers retain
generic type inference and the original module/supplied-reader dispatch.
Root passes 17 baseline and post-extraction characterizations/regressions,
then all 143 affected examples in each of DEBUG and RELEASE (21 unique files,
three serial disjoint groups per mode), with zero failures/errors/pending.
A seeded direct-owner bypass fails specifically on missing facade traces;
root restores the candidate before final gates. Exact moved-body/facade/loader
comparison, source/spec hash reconciliation, private visibility and hygiene
pass. Writer/reader/table are 25,202/15,726/6,786 lines. Scoped hostile verdict:
ROBUST for this neutral ownership move only. No new type/profile admission,
stock oracle, full-inventory rerun or performance certificate is claimed.
The execution scope and refresh conditions are in
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous architecture checkpoint (2026-10-04): the reader's four nested
temporal/Decimal payload reconstruction loops share one private stateless
89-line `NestedFixedWidthPayloadDecoder` class/file. All preflight, selected
I/O, type/range checks and resource policy stay in the facade. Inline callbacks
preserve inherited private decoder dispatch and skip every hidden NULL slot.
Root passes the four expanded public characterizations before and after
extraction, then all 361 affected examples in each of DEBUG and RELEASE
(18 unique files, two serial disjoint groups per mode). A seeded callback-under-
NULL mutation leaves values unchanged but fails the offset witness; root
restores the candidate before final gates. Exact moved-body/prefix/facade/loader
comparison, private visibility and hygiene pass. The reader is 15,726 lines;
writer/table remain 25,466/6,786. Scoped hostile verdict: ROBUST for this neutral
move, not broader admission, complete modularization or performance. No stock
oracle or complete-inventory rerun is claimed. Executed scope and refresh
conditions are in [MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous architecture checkpoint (2026-10-04): pure JSON typed-path declaration
grammar belongs to one private stateless 52-line `JsonTypedPathDeclaration`
class/file. Public lookup stays in the facade; parsing receives the calling
class as a generic policy. Root caught and corrected two inherited-dispatch
regressions in the first extraction, then passes all 182 affected examples
together in each of DEBUG and RELEASE over 21 unique files. The eight public
characterizations plus four integration scans also pass an exact-original
method baseline replay. Root verifies moved bodies, complete facade/loader
remainder, seeded error/pinned-policy refusals, private visibility and hygiene.
The reader is 15,780 lines. Public grammar, errors, base-class type/layout
admission and I/O remain unchanged. Scoped hostile verdict: ROBUST only for
this corrected ownership move; no stock oracle or full-inventory rerun is
claimed. Large-facade modularization remains open. Replay and the refuted
fixed-base-policy route are in
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous architecture checkpoint (2026-10-04): the reader's twelve metadata
text-grammar helpers move unchanged into one private stateless 170-line
`PartMetadataTextParser` class/file. Root verifies exact bodies/signatures,
the complete facade remainder and loader order; six literal characterizations
pass before and after extraction. All 155 affected reader/table/catalog/Object
examples pass together in each of DEBUG and RELEASE. A corrected seeded
mutation control is refused, external access fails on the private constant,
and formatter/diff checks pass. The reader is now 15,820 lines. Public API,
grammar, errors, type/layout admission and I/O policy are unchanged; the
stricter selected-JSON probe stays separate. Scoped hostile verdict: ROBUST
for this ownership move, not full modularization or performance. No stock
oracle or complete-inventory rerun is claimed for this slice. Its executed
boundary and replay inventory are in
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous architecture checkpoint (2026-10-04): W150 moves the existing 67
writer schema/substream/serialization metadata helpers to one private
518-line `PartSchemaMetadata` class/file. Root verifies exact moved bodies,
the facade remainder and loader order; five literal characterizations pass
before and after extraction, and all 574 affected RELEASE examples pass
across 110 unique files together. Seven fresh library-owned parts pass
actual stock ATTACH/CHECK, nominal types and full/selected literal queries;
an independent Ruby checker repeats 30 fresh stock queries. The public API,
emitted metadata and admitted types/layouts are unchanged. Scoped hostile
verdict: ROBUST for the ownership move. The writer is still 25,466 lines;
large-facade decomposition remains open. The execution seal is in
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous physical checkpoint: W149 binds ordinary recursive normalized
BASIC Variant lanes to Wide physical names and role-owned combined prefixes.
Root passes 64 focused DEBUG, 533 affected RELEASE examples (68 unique files
together) and 2,452 complete-inventory examples (381 unique files in sixteen
serial disjoint non-release groups, not a combined-process run). Six fresh
stock fixtures and six exchanges with library-emitted lanes pass complete
roster/grid checks, actual ATTACH/CHECK and literal full/middle RowBinary;
a separate Ruby oracle repeats 54 fresh queries, including a valid wrong-value
control. These exchanges borrow stock envelopes: at that checkpoint declared
Object Variant/Dynamic and new public whole-part profiles remained closed.
W151 separately supersedes the bounded typed-Variant refusal. Scoped hostile
verdict: ROBUST. See
[VARIANT_PHYSICAL_BINDING_FRONTIER.md](VARIANT_PHYSICAL_BINDING_FRONTIER.md).

Previous bulk checkpoint: W148 implements paired normalized BASIC
Variant bulk lanes through ordinary recursive containers and eligible LC
sites. Final focused DEBUG passes 50 examples; affected RELEASE passes 517
examples across 66 unique files together. Two fresh stock Wide lane/grid
fixtures and both library-emitted Native payloads pass independent literal
checks, including a valid wrong-value control. Final complete-inventory
passes 2,434 examples across 378 unique files in sixteen serial disjoint
non-release groups, not a combined-process run. Formatter, Ruby syntax and
diff checks pass; the scoped hostile verdict is ROBUST. Physical binding,
declared Object Variant/Dynamic and new public part profiles remain closed.
See [VARIANT_RECURSIVE_BULK_FRONTIER.md](VARIANT_RECURSIVE_BULK_FRONTIER.md).

Separate architecture checkpoint: the existing public writer JSON typed-path
descriptor and alias have moved unchanged to their own 17-line owner. Root
passes two standalone constructor/import examples and 67 adjacent examples
in each of DEBUG and RELEASE, with exact moved-body/facade/loader checks.
No type, physical profile or writer behavior changes; the large facade refactor
remains open. See [MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).

Previous logical checkpoint: W147 adds paired generic Variant
descriptors and owned RowBinary values, with canonical arm identity, NULL and
legal recursive compositions. Root passes 62 focused DEBUG, 503 affected
RELEASE examples (64 unique files together) and 2,420 complete-inventory
examples (376 unique files, sixteen serial disjoint non-release groups, not
a combined-process run). The independent literal stock/library exchange
passes seven rows in each direction plus a valid 42-to-43 wrong-value control.
This is a logical codec prerequisite: generic Variant bulk/physical lanes,
declared Object Variant/Dynamic and new public part profiles remain closed.
The scoped certificate is in
[VARIANT_VALUE_KERNEL_FRONTIER.md](VARIANT_VALUE_KERNEL_FRONTIER.md).

Previous whole-part checkpoint: W146 admits canonical declared
LowCardinality fields in normalized Object/JSON, including legal recursive
compositions and LC(Nullable(T)). The existing independent complete-part
writer and file/column/table/catalog consumers share role-owned dictionary
prefixes and complete-grid replay. Root passes 112 focused DEBUG, 406 affected
RELEASE examples (52 unique files together) and 2,405 complete-inventory
examples (374 unique files, sixteen serial disjoint non-release groups, not
a combined-process run). Eight native/library cells pass actual CHECK,
four independent library-part ATTACH operations, exact nominal types and
full/middle ordered literal RowBinary under both ordinary String profiles
and BASIC/COMPACT Dynamic modes. A separate Ruby checker rechecks all eight
cells and a valid wrong-value store with 74 fresh stock queries. These are
whole library-owned parts, not borrowed stock envelopes. The physical matrix
qualifies seven declared witnesses, not every eligible leaf/product/profile.
Dynamic/shared LC and Object BFloat16 remain refused. Scope and execution
lineage are in
[OBJECT_DECLARED_LOW_CARDINALITY_FRONTIER.md](OBJECT_DECLARED_LOW_CARDINALITY_FRONTIER.md).

The overall objective is still open: paired type/layout coverage and
MV/projection interoperability first, memory/performance afterward. Shared
codec/planner owners have separate files, but the large legacy facades have
not yet been fully decomposed. No stock-reader speed-parity claim is made.

## Earlier checkpoint lineage

W145 binds ordinary recursive LowCardinality bulk roles to physical
dictionary/index filenames, including W144's raw Float transport. Root passes
99 focused DEBUG, 324 affected RELEASE and 2,395 full-inventory examples
(372 unique spec files, 16 disjoint non-release groups). Eight stock Wide parts
and eight exchanges with library-emitted lanes pass roster/grid/value checks
and actual stock ATTACH/CHECK/RowBinary; a separate literal Ruby oracle
rechecks all sixteen tables and the wrong-value control with 51 fresh queries.
Those exchanges borrow stock envelopes. They do not qualify an independent
whole-part writer or public Object facade admission; W146 separately does so
within its declared-field profile. See
[LOW_CARDINALITY_PHYSICAL_BINDING_FRONTIER.md](LOW_CARDINALITY_PHYSICAL_BINDING_FRONTIER.md).

Source checkpoint: shared writer extraction `571dc3c`, sparse-consumer Tuple
correction `9d87293`, W128 normalized whole-part checkpoint `1c5bab4`, and
the W129 bounded Object catalog integration, W130 mixed table delivery
`4b18812`, W131 declared Int64 `02dd99f`, W132 paired numeric declared
fields `e043be7`, W133 paired declared Date/Date32 `2e150f4`, W135
paired bare declared UUID/IPv4/IPv6 `ffa5730`, W136 paired bare
declared FixedString(N) `700d5b8`, W137 canonical bare declared
Decimal(P, S) `73914c8`, W138 canonical bare declared Enum8/Enum16 `0c63c32`,
W139 paired declared DateTime/DateTime64/Time/Time64 `281b0d6` in
[JSON_GENERAL_STORAGE_FRONTIER.md](JSON_GENERAL_STORAGE_FRONTIER.md).
W140 adds recursive Object declared fields over W139; its scoped certificate
is in [OBJECT_RECURSIVE_DECLARATIONS_FRONTIER.md](OBJECT_RECURSIVE_DECLARATIONS_FRONTIER.md).
W134 extracts nine existing Array/Map row/slice owners to separate files,
preserving their exact bodies and API. Root passed 22 focused DEBUG, 37 adjacent
RELEASE and 2,242 complete-inventory examples (353 unique specs, 15 disjoint
non-release groups), plus a fresh unchanged W133 stock regression. This is
bounded behavior-preserving extraction, not full facade modularization.
The executed certificate and responsibility-level owner boundaries are in
[MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md).
W136 root gates pass 52 focused DEBUG, 177 adjacent RELEASE and 2,260
complete-inventory examples (357 unique specs in 15 disjoint non-release
groups), plus the eight-cell FixedString stock oracle and fresh unchanged
UUID/IP, Date and numeric regressions. Its scoped hostile verdict is ROBUST
in the JSON frontier; the full-inventory result is not a combined-process run.
W137 root gates pass 61 focused DEBUG, 186 adjacent RELEASE and 2,269
complete-inventory examples (359 unique specs in 15 disjoint non-release
groups). Its fresh eight-cell Decimal stock matrix passes exact nominal
types, scale-preserving text, independent RowBinary, actual CHECK for all
cells and ATTACH for the four library-owned parts. The JSON frontier retains
the complete gate record and residual scope; schema coverage of all 3,002
legal precision/scale pairs is not exhaustive physical part qualification.
W138 root gates pass 72 focused DEBUG, 197 adjacent RELEASE and 2,280
complete-inventory examples (361 unique specs in 16 disjoint non-release
groups). Eight fresh native/library Enum cells pass nominal maps, labels,
literal signed RowBinary, actual CHECK and four library ATTACH operations;
an independent Ruby checker rechecks all eight stores without Crystal codecs.
Five fresh unchanged neighboring stock oracles pass. Full-width map admission
(256/65,536 entries) is schema evidence, not exhaustive physical-map coverage.
W139 root gates pass 83 focused DEBUG, 470 adjacent RELEASE and 2,291
complete-inventory examples (363 unique specs in 16 disjoint non-release
groups). Eight fresh native/library cells cover 37 temporal declarations,
every scale 0..9 and sampled implicit/explicit/alias/fixed zones; all actual
CHECK and four library ATTACH operations pass. An independent arithmetic/Ruby
checker rechecks all eight stores, and six unchanged neighboring stock oracles
pass. This is a bounded temporal Object certificate, not all-zone/recursive
or current-master executable qualification.
W140 root gates pass 109 focused DEBUG, 496 adjacent RELEASE and 2,317
complete-inventory examples (367 unique specs, 16 disjoint non-release groups).
Eight fresh cells qualify 13 Array/Map(String,V)/Tuple/Nullable field witnesses,
with all actual CHECK results and four library ATTACH operations. A manual
Ruby checker independently rechecks all eight live stores and 4,496 RowBinary
bytes; seven unchanged neighboring stock oracles pass. Schema admission over
W139 leaves is broader than this finite physical sample. Separate grammar,
descriptor, Tuple-name and catalog-accounting owners leave legacy facades
unchanged; this is not all types, all layouts or completed modularization.
W141 adds the paired nominal LowCardinality descriptor/owned row-value kernel,
including recursive containers and LC(Nullable(T)) over represented eligible
leaves. It preserves the narrower persisted Object/bulk boundaries rather
than treating RowBinary compatibility as dictionary/index part support.
Root passes 98 focused DEBUG, 206 affected RELEASE and 2,332 complete-inventory
examples (368 unique specs, 16 disjoint non-release groups), plus nine
bidirectional nominal row witnesses and descriptor/name negative controls.
The current transition and independent source/runtime evidence are in
[OBJECT_LOW_CARDINALITY_FRONTIER.md](OBJECT_LOW_CARDINALITY_FRONTIER.md).
W142 adds the standalone shared physical LC dictionary/index prerequisite in
[LOW_CARDINALITY_BULK_STORAGE_FRONTIER.md](LOW_CARDINALITY_BULK_STORAGE_FRONTIER.md).
Root passes 72 focused DEBUG, 241 affected RELEASE and 2,361 complete-inventory
examples (369 unique specs in 16 disjoint non-release groups), plus nine exact
native lane/grid witnesses, nine stock Native consumers and four cause-specific
corruption/comparator controls. Stock consumption converts global framing to
Native additional-only framing; this is not a new library-part ATTACH/CHECK.
It does not widen recursive bulk, Object, Dynamic or complete-part admission.
W143 integrates that shared owner into ordinary recursive `BinaryBulkCodec`
for root LC and legal Array/Tuple/Map/Nullable compositions over eligible
non-floating represented leaves. Root passes 80 focused DEBUG, 255 affected
RELEASE and 2,375 complete-inventory examples (370 unique specs, 16 disjoint
non-release groups), three complete native container lane/grid witnesses and
seven stock Native consumers including a valid wrong-output control. A separate
Ruby comparator checks all 63 stock rows against literal types/RowBinary.
The executed certificate is in
[LOW_CARDINALITY_RECURSIVE_BULK_FRONTIER.md](LOW_CARDINALITY_RECURSIVE_BULK_FRONTIER.md).
In W143, Float LC composition and persisted Object/Dynamic/physical-part
binding remained explicitly closed. W144 supersedes only that Float bulk
guard. W145 subsequently admits generic physical role/name binding, while
keeping Object/Dynamic and existing whole-part facade boundaries closed at
that checkpoint. W146 supersedes only the bounded typed-Object LC refusal.
Neither shared bulk nor filename binding qualifies a new standalone writer.
Reviewed on 2026-10-04. This is a navigation summary, not a new compatibility
certificate; the linked frontier documents retain their tested profiles,
source/runtime identities and executed evidence.

## What is usable now

- `BinaryDataType.qbit(QBitType)` and `BinaryValue.qbit(QBitValue)` bridge
  dedicated QBit owners into descriptor/scalar/envelope and normalized bulk
  codecs for root QBit/direct Nullable(QBit). `qbit_type`, `qbit_value` and exact
  element/dimension/stride identity remain nominal, not numeric or Array
  aliases. `BinaryBulkPhysicalPlan` binds zero-based logical plane roles to
  one-based `payload%2E1` physical names; bulk planes are not scalar raw-element
  bytes. Existing dedicated part/table/offline consumers remain unchanged.
  Arbitrary-schema/container-QBit parts and QBit-in-Object remain refused.
  Final paired gate status is in
  [the W179 frontier](QBIT_BINARY_KERNEL_FRONTIER.md).
- W178 pairs ordinary Count with bounded canonical argument metadata through
  logical codecs, complete two-column Wide/LZ4 parts, typed table/window/
  candidate scans and exact DDL-bound offline `.values`. The native certificate
  covers 63 canonical argument profiles plus inherited no-argument controls,
  not every recursive argument product or 63 new physical serializers. Use
  `batch.aggregate_count_states_for(column, expected_type)` for nominal
  BinaryValue states; the batch Slice is callback-borrowed, copied state
  handles and `.values` are owned. Transformed `nothingUInt64`, other aggregate
  functions and unqualified outer/storage products remain outside W178. The
  later transform profiles qualify selected Count projection payloads. See
  [the W178 frontier](AGGREGATE_COUNT_ARGUMENTS_FRONTIER.md).
- `BinaryDataType.dynamic` and `BinaryValue.dynamic` provide nominal-cap
  identity and paired generic logical Dynamic values. W153 preserves selected
  type/value identity, recursive containers and typed NULL distinctions;
  borrowed persisted consumers and unqualified bulk/physical/Object lanes
  remain fenced. A logical envelope is not a ColumnDynamic slot/roster plan
  or a new complete-part writer.
- `BinaryDynamicBulkPlan` pairs actual Dynamic rosters with immutable
  occurrence paths, including declared containers, static Variant arms and
  nested Dynamic inside actual arms. `BinaryDynamicStructureStreams` provides
  detached complete structure blobs. Paired structure decode/encode and
  logical role rosters are available under shared operation budgets. See
  [the W154 frontier](DYNAMIC_BULK_STRUCTURE_FRONTIER.md).
  W157's `statistics_offset_for(path)` retains the relative pre-statistics-flag
  position for exact decoded bytes or the same plan's emitted structure,
  including an absent-statistics flag. It does not itself certify arbitrary
  stream binding. See
  [the W157 frontier](DYNAMIC_STATISTICS_OFFSETS_FRONTIER.md).
- `BinaryDynamicBulkCodec` and `BinaryDynamicBulkStreams` pair those structures
  with normalized generic Dynamic values and complete per-role mark grids.
  Exact stored-site rosters control ordinary versus SharedVariant selection;
  actual LC-bearing arms keep full sparse schedules across selected windows.
  Supplied statistics are preserved, not recomputed as a publication
  certificate. This API does not itself bind physical files or admit a new
  whole-part writer. See
  [the W155 frontier](DYNAMIC_BULK_VALUE_FRONTIER.md).
- `BinaryDynamicBulkPhysicalPlan` explicitly binds the prepared actual-roster
  plan to separate Dynamic structure/data names and data-prefix ownership.
  It preserves recursive Array levels, ordinary versus SharedVariant String,
  LC stop-site budgets and whole-basename hashing. Default no-roster physical
  consumers remain closed. The finite W156 stock certificate is limited to
  the pinned single-stream/BASIC/Dynamic V3 fixture in borrowed Wide envelopes;
  it is not independently authored complete-part or declared Object Dynamic
  support. See [the W156 frontier](DYNAMIC_PHYSICAL_BINDING_FRONTIER.md).
- `BinaryDataType.variant`, `BinaryValue.variant` and `variant_null` provide
  the shared canonical logical Variant kernel. Paired descriptor/value codecs
  retain nominal arm identity, recursive values and explicit NULL. W148 adds
  normalized BASIC discriminator/sparse-arm bulk lanes, ordinary containers
  and eligible LC replay. W149 adds shared ordinary recursive physical names
  and combined prefixes, not a new public whole-part facade; see W147-W149
  certificates. W151 separately admits declared Variant in the existing
  bounded complete-Object writer and public consumers, not an arbitrary-schema
  standalone Variant part writer.
- `WidePart` and `WidePartTable`: selected-column and typed reads, including
  windowed delivery. The public contracts admit explicit physical profiles,
  not arbitrary ClickHouse parts or recursive type combinations.
- Paired part readers/writers cover broad primitive, String/FixedString,
  Nullable, Enum, Decimal, identifier, temporal, container and geometry
  families, including QBit and several LowCardinality/Variant/Dynamic profiles.
  Exact supported declarations, wrappers and layouts are in
  [EMBEDDED_MERGETREE_FRONTIER.md](EMBEDDED_MERGETREE_FRONTIER.md) and its
  linked family frontiers. A supported scalar does not imply every container
  or serialization profile containing it.
- `WidePartWriter.write_uint64_object_pair`: a complete standalone normalized
  JSON/Object part from library-owned keys, explicit schema/rosters and
  documents, without borrowed stock sidecars. W128 qualifies hashed Wide,
  Object V3/Dynamic V3, one-bucket shared MAP, LZ4 and plain adaptive marks;
  W128 declared typed fields are UInt64/String. Five fresh parts passed actual
  stock ATTACH/CHECK=1/full/PK SQL and explicit file-reader full/middle/zero windows.
  W129 adds bounded catalog Object materialization; W130 adds the separately
  qualified mixed typed-table reader. Neither widens the writer to multiple
  Object columns or arbitrary schemas. W132 admits declared UInt8/16/32/64/128/256,
  Int8/16/32/64/128/256, Float32/64, Bool and String through those same owners.
  Four fresh native and four library-owned parts pass actual CHECK/full/PK SQL,
  independent numeric RowBinary and file/column/catalog/table consumer checks,
  including float signed zero, infinity and NaN payloads. Bool is nominally
  distinct from UInt8; logical writes canonicalize true to byte 1. BFloat16 is
  excluded by the measured stock Object schema gate. String 0/1 × BASIC/COMPACT
  is qualified in both directions; this is still normalized Object V3/MAP,
  not arbitrary JSON. W133 adds bare declared Date/Date32 through the same
  writer and public consumers: eight fresh native/library matrix cells pass
  calendar/day-code/type/byte checks, actual CHECK and exact RowBinary; two
  separate raw Date32 extrema cases qualify transport only, not calendar range.
  W135 adds bare declared UUID/IPv4/IPv6 through the same fixed-value and
  bulk owners. Eight fresh native/library cells pass actual CHECK (and
  ATTACH for library-owned parts), canonical text, nominal SQL types,
  independent literal RowBinary and public file/column/catalog/table consumers.
  Twelve seeded comparator
  controls reject byte/order, same-width nominal, serializer, grid and CHECK
  mismatches. UUID remains distinct from UInt128/IPv6, and IPv4 from UInt32.
  W136 adds canonical bare declared FixedString(N), retaining N as nominal
  identity and using existing exact-width payload/bulk owners. The schema
  admits N=1..16777215; stock part qualification covers N=1/3/16/17/31/257
  across eight fresh native/library cells, with exact bytes, padding, UTF-8
  byte lengths, actual CHECK and public consumer/PK checks. N>256 requires
  the server's suspicious-type opt-in; maximum-N evidence is schema-only.
  Library raw inputs require exactly N bytes, without implicit text padding.
  W137 adds canonical bare Decimal(P, S), P=1..76 and S=0..P, through the same
  fixed-value/bulk, writer and public consumers. All 3,002 legal schema pairs
  pass constructor/parser checks; independent stock qualification samples
  nine P/S witnesses across all four storage widths in eight fresh cells.
  Raw signed coefficients, precision, scale and width stay exact; this is
  storage interoperability, not Decimal arithmetic/conversion/rounding.
  W138 adds canonical bare Enum8/Enum16 with exact width and complete
  label/code-map identity, all eight canonical escapes and opaque label bytes.
  Existing fixed-value/bulk owners provide paired writer/reader transport;
  stock part evidence covers seven-entry maps with signed extrema across the
  same eight cells. Same-width integer aliases and changed maps are not equal.
  Full 256/65,536-entry maps remain eligible with sufficient logical budgets.
  The shared declared-field policy now admits 21 static nominal types plus
  the FixedString, Decimal and Enum families. W139 adds canonical DateTime/
  DateTime64/Time/Time64 through one declaration owner and the same paired
  transport/consumer paths. Scale and exact implicit/explicit/alias/fixed zone
  identity are retained; eight cells qualify every scale and sampled zones.
  Default-scale aliases remain refused. W140 adds canonical recursive Array,
  Map(String,V), named/unnamed Tuple (including Tuple()) and legal Nullable
  fields over the W139 leaves through the same paired writer/reader/consumer
  paths. Nested Maps require exact String keys; Nullable cannot immediately
  wrap Array, Map or Nullable. Thirteen recursive witnesses are physically
  qualified across the eight cells; every recursive leaf/product is not.
  W146 adds declared LC over the eligible represented Object leaf intersection,
  including LC(Nullable(T)) within those compositions. Seven field witnesses
  are physically qualified across eight native/library cells. Selected reads
  replay all Object physical lanes if any typed field contains LC; only the
  requested documents are materialized. Catalog `.values` may repeat replay
  per mark. This is correctness admission, not selective I/O or a performance
  certificate. Dynamic/shared LC remains outside the Object profile. See
  [the declared LC frontier](OBJECT_DECLARED_LOW_CARDINALITY_FRONTIER.md).
  W151 adds canonical declared Variant through the same complete-part and
  public consumer owners. Seven recursive witnesses have independent stock
  and library-owned part evidence, including NULL, unused arms and LC keys
  reused across marks. Plain non-LC Variant preserves selected body reads;
  LC anywhere in a typed tree requires complete replay. Every physical grid
  is checked, including zero windows; untouched body frames are not all
  authenticated by a selected read. Typed Dynamic, COMPACT Variant and general
  Object layouts remain refused. See
  [the declared Variant frontier](OBJECT_DECLARED_VARIANT_FRONTIER.md).
  The inherited timezone manifest still lacks runtime-added America/Coyhaique.
  See
  [the example](../examples/write_object_document_part.cr) and
  [the qualified frontier](JSON_GENERAL_STORAGE_FRONTIER.md).
- `OfflineCatalog`: disk-based Atomic metadata discovery, database/table/
  column objects and part candidates. `catalog[db][table][column].values`
  explicitly materializes a bounded owned column; it is not a lazy result.
  Normalized whole-JSON columns now return owned `ObjectDocument` values
  within the W129 declaration/layout profile, with aggregate cross-part
  logical, row, String and recursive-cell limits. That accounting is not an
  RSS or pre-decode transient-memory ceiling. See
  [read_object_catalog.cr](../examples/read_object_catalog.cr).
  W130 separately admits selected normalized Object roots, alone or mixed
  with existing typed columns, through full batches, physical windows and
  bounded UInt64-PK candidate delivery. More than one selected Object root
  is kept separately bound. `batch.object_documents_for(column)` exposes
  callback-scoped slices of immutable retainable document handles. See
  [read_object_table.cr](../examples/read_object_table.cr).
  Synthetic `catalog["system"]["part_candidates"]["rows"].values` is supported;
  these are candidates, not server-proven Active parts or the real `system.*`
  tables. See [OFFLINE_CATALOG_FRONTIER.md](OFFLINE_CATALOG_FRONTIER.md) and
  [OFFLINE_PART_CANDIDATE_VALUES_FRONTIER.md](OFFLINE_PART_CANDIDATE_VALUES_FRONTIER.md).
- Primary-index granule pruning is available for the bounded UInt64 key
  profile. Candidate scans deliver complete selected granules; application
  code must apply the exact residual predicate. See
  [PRIMARY_KEY_GRANULE_PRUNING_FRONTIER.md](PRIMARY_KEY_GRANULE_PRUNING_FRONTIER.md).
- `EmbeddedMergeTreeTable`: a Crystal-owned experimental table with one
  UInt64 key, one String value and the `all` partition; insert, reopen, merge,
  candidate scans and explicit reclamation. Its process-atomic commit-marker
  protocol is not a ClickHouse server data-root lifecycle or power-loss
  durability guarantee. See [examples/README.md](../examples/README.md).

## Important remaining boundaries

1. **General JSON compatibility.** W117-W151 provide
   reusable type/value, bulk, structure, binding, transport, normalized Object
   reader, column writer and complete normalized whole-part owners. W128
   generates every pre-ATTACH file from owned inputs and has fresh stock
   qualification; W127's older shell-based oracle is not the whole-part
   certificate. The catalog now dispatches whole normalized JSON through
   `ObjectColumnReader`, and W130 integrates that bounded profile into public
   mixed `WidePartTable` batches/windows and UInt64 PK candidates. W132 admits
   the numeric primitive family, Bool and String declared fields with paired
   stock evidence; W133 adds bare Date/Date32 with independent calendar and
   signed raw-carrier checks; W135 adds bare UUID/IPv4/IPv6 with independent
   text, nominal and byte-order evidence; W136 adds canonical bare
   FixedString(N) with bounded parameter grammar and independent fixed-byte
   evidence; W137 adds canonical bare Decimal(P, S) with exact persisted P/S
   identity and independent signed coefficients; W138 adds canonical bare
   Enum8/Enum16 with nominal full-map and independent label/signed-byte checks.
   W139 adds canonical DateTime/DateTime64/Time/Time64 with exact scale/zone
   identity and independent ticks/text checks. W140 adds recursively bounded
   Array/Map/Tuple/Nullable declared fields and catalog descriptor-tree charging.
   W146 adds bounded canonical declared LC with shared physical state replay
   and an independent whole-part certificate. W151 adds bounded canonical
   declared Variant with a paired prefix owner and independently owned whole
   parts. W158 adds direct declared Dynamic with exact per-path actual rosters,
   retained first-parse metadata and independently authored complete parts in
   its finite BASIC profile. W159 extends explicit declared Dynamic rosters
   through legal recursive wrappers, with separate Array/Tuple/Map whole-part
   qualification. Unqualified Dynamic/Variant/LC leaves/products, Map LC keys, and
   the inherited timezone-profile gap remain open within Object,
   even where standalone part support exists. The older persisted scalar
   typed-path behavior is unchanged. W180 separately admits a root nominal JSON
   v0 descriptor and structured scalar RowBinary row, with a closed child grammar
   and seven paired witnesses; it does not widen these physical Object owners.
   See [JSON_BINARY_KERNEL_FRONTIER.md](JSON_BINARY_KERNEL_FRONTIER.md).
   W252 unifies nonempty raw typed-path identity and SQL quoting across embedded
   descriptors, root Object schemas and existing Dynamic bindings, with finite
   reciprocal physical evidence for dotted/percent/backtick/equals names.
   W253 additionally qualifies finite SKIP-path metadata and reciprocal handoffs;
   REGEXP/RE2, JSON text normalization, invalid-UTF-8 physical names and all
   enclosing products remain open. Neither adapter implies arbitrary
   JSON schemas or physical layouts; Default serialization metadata is still
   required. W217 now qualifies selected whole-Object projection child reads
   in its finite schema-bound profile; freshness/provenance is not implied. See
   [JSON_GENERAL_STORAGE_FRONTIER.md](JSON_GENERAL_STORAGE_FRONTIER.md).
   W140's finite physical profile and executed gates are in
   [OBJECT_RECURSIVE_DECLARATIONS_FRONTIER.md](OBJECT_RECURSIVE_DECLARATIONS_FRONTIER.md).
2. **Additional physical profiles and recursive composition.** Normalized
   Wide/SUFFIX Object V3 with explicit rosters and one-bucket MAP is not general
   JSON/Dynamic compatibility. W190/W195 already qualify finite bucketed MAP
   and advanced v2/v3 profiles; remaining layouts/products and other structure
   versions, Compact parts and unqualified wrapper/container combinations need
   their own paired evidence. Existing logical binary codecs alone do not
   widen public part admission. W147 qualifies the generic Variant logical
   kernel; W148 implements normalized BASIC discriminator/sparse-arm bulk,
   and W149 qualifies generic Wide physical binding with combined prefixes
   and finite stock witnesses, not a standalone general writer. Specialized
   prefix streams and COMPACT Variant remain unqualified by that binder.
   W151 qualifies the separate declared-Object BASIC Variant profile, not
   every physical product admitted by its schema grammar.
   W152/W153 qualify nominal Dynamic descriptors and generic logical values;
   W154 adds actual per-occurrence structure/roster planning and W155 pairs it
   with normalized bulk values and complete mark grids. W156 adds explicit
   physical binding with a finite single-stream/BASIC/Dynamic V3 stock
   certificate in borrowed Wide envelopes. W157 retains the per-site
   statistics-flag boundary needed by metadata marks. W158 binds exact child
   streams to those offsets and integrates direct declared Object Dynamic with
   a finite independently authored whole-part certificate. Other physical
   products and independently authored general complete parts remain open.
   W159 binds recursive declared Object Dynamic sites in its separate finite
   paired profile; that is not qualification of every admitted schema product.
   Equal nominal Dynamic types do not imply
   equal per-part or per-site state.
   W171 pairs nominal unflattened Nested through the inherited recursive
   Tuple/scalar storage plan and explicit part/table/offline entrypoints.
   Its native whole-part witness is one three-leaf profile, not every schema
   product. W173 pairs an explicit flattened shared-offset part view/writer for
   direct scalar/Nullable leaves. W174 qualifies explicit typed table/offline
   context mapping for the exact two-column DDL profile; implicit discovery and
   general context mapping remain unqualified. W178 extends W175-W177's ordinary
   Count state to bounded canonical argument metadata through logical codecs,
   explicit Wide/LZ4 part readers/writers, typed table/window/candidate scans
   and exact DDL-bound offline `.values`. Its finite native matrix covers 63
   canonical argument profiles, not every recursive argument product. W223
   adds finite Sum-family state storage; W224-W226 add source-eligible static,
   Variant and generic Dynamic composition. W227 adds Avg over source-valid
   leaf kinds with 148 finite paired root profiles. W237 adds finite unary
   Min/Max state grammars over admitted static arguments. W255 adds the 36
   bare-integer groupBitOr/And/Xor root signatures and one named Array(Tuple)
   native witness, reusing existing recursive codecs. Other AggregateFunction
   states, admission shells/combinators and unqualified outer/storage products/
   layouts remain outside these certificates. Broader
   SimpleAggregateFunction carriers/functions/parameters/aliases remain
   unqualified; aggregate states and ordinary stored values are not
   interchangeable capabilities. W163 extends W161's nine canonical unary,
   non-parametric SimpleAggregateFunction identities to ten standard numeric
   carriers under the exact 77-pair eligibility law, with scalar/outer Nullable
   Wide readers/writers and their table/catalog consumers. W164 adds raw wide
   integers and BFloat16 in 41 more scalar pairs, 82 with outer Nullable,
   through those same owners. W168 adds any/anyLast/min/max with String and
   FixedString(N), scalar or outer Nullable, with finite stock width witnesses.
   W169 adds canonical Decimal(P, S) carriers under their separate five-function
   all-width / sum-only-128/256 law, with exact function/P/S/width/shape through
   the same public consumers. W170 adds Date/Date32/DateTime/DateTime64/Time/
   Time64 for any/anyLast/min/max, scalar or outer Nullable, retaining exact
   temporal leaf/scale/zone and raw carrier identity. Inner Nullable children,
   broader products and other functions/parameters/aliases remain outside the
   current certificate; the other five canonical functions refuse temporal
   children under the separately measured stock construction law.
   The latest finite gate state is recorded in
   [SIMPLE_AGGREGATE_TEMPORAL_FRONTIER.md](SIMPLE_AGGREGATE_TEMPORAL_FRONTIER.md), not a claim of
   complete SimpleAggregateFunction or AggregatingMergeTree execution support.
   W160 now pairs Interval descriptors, values,
   normalized bulk and generic physical composition plus independently authored
   scalar/Nullable whole parts. Recursive and LC Interval codec admission is
   not a public whole-part certificate for every composition.
   W172 initially paired the nominal Nested descriptor and ordinary logical
   value/bulk kernel with specialized products refused. W248/W249 later reuse
   the static and Dynamic physical owners for finite LC/Variant and recursive
   Dynamic-bearing Nested profiles. Their explicit handoff and native matrices,
   not the historical W172 refusal, define current admitted products.
   The general descriptor kernel admits W178's ordinary Count canonical
   arguments, W223's finite sum/sumWithOverflow/sumKahan state families and
   W227's source-valid avg argument family.
   W224 adds source-eligible static composition, W225 adds static Variant
   alternatives, and W226 adds generic Dynamic scalar/V3 known/shared state
   routes. Other aggregate families/versions and Custom remain outside it;
   logical admission does not qualify every physical product. W180 initially
   admitted root JSON v0 descriptors and structured scalar RowBinary values;
   W181/W182 then reuse recursive child laws and later physical owners bind
   finite persisted products. W250/W251 connect legacy Dynamic metadata and
   canonical JSON names to those owners. W252 qualifies shared raw-path identity
   with 286 examples per mode and four reciprocal native cells. W253 adds finite
   SKIP-path policy with 329 examples per mode and four fresh reciprocal cells.
   None of these certificates implies REGEXP/RE2, arbitrary persisted JSON
   layouts or every recursive child type.
   W179 now pairs QBit/QBitWithStride tags,
   scalar RowBinary and normalized bulk for root/direct Nullable only; its
   finite native matrix does not admit container, borrowed Object or arbitrary
   complete-part products. SimpleAggregateFunction's tag is
   now paired only within the W163/W164 numeric, W168 text, W169 Decimal and
   W170 temporal profiles.
   This is not an inventory of wholly absent physical types: dedicated Object,
   geometry and QBit owners already cover narrower persisted profiles. Set and
   Function descriptors are also absent, but the current ClickHouse source
   makes them IDataTypeDummy expression intermediates that cannot be stored in
   tables; they are not outstanding MergeTree column serializers. See
   `src/DataTypes/{DataTypesBinaryEncoding.h,IDataTypeDummy.h,DataTypeSet.h,
   DataTypeFunction.h}` in the pinned source checkout. Ordinary type aliases
   likewise do not automatically introduce new wire families.
3. **MV/projection coverage.** Offline declaration metadata and explicit reads
   of supported physical Wide and Compact projection children are available.
   W287 and W288 bind selected children to the parent checksum manifest before
   yielding rows. The persisted MV materializer is one explicit-TO identity
   projection over unpartitioned `k UInt64, v String`. W256 and W289 qualify
   atomic publication of caller-precomputed, non-nested Wide and Compact
   projection children through existing column owners, including the parent
   checksum summary. W257 adds a candidate-scoped
   typed scan of one source part, caller-run filtering/computation/rekeying and
   publication of detached columns bound to an exact target DDL roster. The
   scan must complete under the one-shot protocol; callbacks cannot reenter or
   hide failures. This is not SQL query execution, SELECT equivalence, provenance,
   trigger/freshness propagation or source-byte immutability. W286 adds Compact
   detached output for an ordinary unpartitioned target with one ascending
   UInt64 key. W290 binds caller-precomputed Wide and Compact projection
   children to the transform target's plain column projection declarations.
   W291 through W294 add Wide aggregate projection children under either
   parent layout with one or two plain UInt64 group keys and any combination of
   `count()`, `sum(value)`, `min(value)`, and `max(value)` over the
   supported UInt64 arguments. W295 through W297 add the same aggregate functions
   for a Compact MRK4 child with one or two plain UInt64 group keys under either
   parent layout. W298 accepts an ordered array of plain UInt64 group keys
   for either child layout. W299 qualifies `.cmrk2` marks for Wide
   aggregate children under both parent layouts. W300 qualifies
   `primary.cidx` indexes with either Wide child mark format. W301
   qualifies them for Compact children with either MRK4 mark format.
   General keys and partitions, additional projection declarations, remaining
   layouts/types and automatic materialization remain open.
4. **General table writing.** The detached-part writers and small
   `EmbeddedMergeTreeTable` are not an arbitrary-schema, arbitrary-partition
   MergeTree writer with compound keys and a server lifecycle.
5. **Responsibility-level architecture.** The reader/writer/table facades remain
   large. Individual new owners have separate files, but the overall refactor
   is unfinished. File count alone does not prove lower coupling.

## Detailed implementation backlog

See [Remaining work](#remaining-work) for the current order. This section
retains the implementation checkpoints and responsibility boundaries.

1. Continue behavior-preserving decomposition. Shared VarUInt/checksums,
   primary index and staging/publication have separate owners; the new Object
   schema, metadata, whole-part orchestrator and catalog materialization
   owners also have separate files.
   W134 moved the nine existing inline Array/Map payload/row classes from
   `wide_part_table.cr` into nine separate files, preserving public names,
   generic signatures, retained ownership and limits. The remaining facade
   was 6,911 lines at W167; at W171 reader/writer/table facade sizes were
   16,221/25,676/7,175 lines.
   That table extraction left reader/writer/table facades at
   16,357/25,781/4,930 lines and a separate 2,051-line Batch. These are sizes,
   not a coupling or performance certificate. The next proposed Batch seam
   is compositional row-handle storage, preserving the injected Tuple store
   and shared Array(Tuple)/Nested store; it is not yet implemented.
   Pure metadata text and JSON typed-path grammar have separate private owners.
   Nested fixed-width temporal/Decimal payload reconstruction now has one
   private owner, with unchanged preflight and inherited private dispatch.
   JSON parsing preserves caller-policy and public-parser overrides; the next
   larger seams are staged validation and physical stream binding, followed
   by reader granule orchestration and table adapters. Each is a separately
   characterized ownership move, not a class per type combination.
   The first writer seam is now executed: the two private generic selectors
   `read_typed_numeric_mark` and `read_typed_nullable_numeric_mark` delegate to
   one private `TypedMarkReadback` owner. W162 now extracts the scalar and
   nullable numeric staged-validator cohort to a separate private owner,
   retaining same-signature facade entry points. W165 extracts scalar/Nullable
   String staged validation into its own private owner; W167 does the same for
   scalar/outer-Nullable FixedString, preserving direct virtual WidePart
   readbacks without moving the I/O/publication lifecycle. W168 adds separate
   text SAF storage-plan and staged-validator owners, reusing PartSchemaMetadata
   for rendering rather than embedding another metadata owner in the facade.
   W169 adds cohesive Decimal SAF declaration/carrier admission and staged
   semantic readback owners in separate files, retaining the existing
   fixed-width codecs and publication lifecycle.
   Other validator
   cohorts and physical stream binding remain separate next seams.
   `Slice(T)`/`forall T`, module reopen overrides and
   supplied-reader virtual dispatch remain pinned. Numeric/nullable and
   temporal readbacks supply positive witnesses; a direct-owner bypass fails
   the selector trace. Metadata tampering remains a separate validator guard,
   not proof that the selector itself ran. Larger validator/I/O seams remain.
   W148 separates the full-mark LC occurrence scheduler from its thin replay
   dispatcher. The existing public `WidePartWriter::JSONTypedPathColumn`
   and associated value alias now have their own owner with exact constructor
   semantics. W150 separately extracts the existing writer metadata renderer
   with exact-move, literal and stock regression evidence. W151 adds one
   role-owned physical-prefix adapter class/file instead of embedding its
   coordinate law in the large facades. The reader metadata text grammar
   now has a separate private owner, without merging the selected-JSON policy.
   Next remain
   shared schema/substream planning, physical I/O/validation, leaf codecs and
   thin table/catalog adapters. W160 adds exact Interval kind, column-grammar
   and semantic reader-gate owners; W161 adds three cohesive nominal-function,
   scalar/Nullable grammar and semantic-gate owners, each in its own file.
   W163 extends those same owners with one centralized function/carrier law
   and semantic numeric gates, not a new hierarchy per pair. Physical I/O stays
   with the checked fixed-width reader and staging stays
   with the existing typed writer. The qualified W162 numeric, W165 String and
   W167 FixedString staged-validator boundaries, dispatch/lifetime/publication guards and the remaining
   validator cohorts are recorded in
   [MODULARIZATION_FRONTIER.md](MODULARIZATION_FRONTIER.md). Keep one
   cohesive class per file rather than one new class per type combination.
   W168/W169/W170 add separate text/Decimal/temporal declaration/storage-plan
   and staged-validation capability owners; these are not neutral extraction
   certificates. The next bounded ownership candidate is the existing scalar
   and Nullable Array-numeric staged-validator cohort, with unchanged facade,
   virtual readback, borrowed lifetime and publication boundaries.
2. Extend paired Object declared fields beyond numeric primitives/Bool/String,
   bare Date/Date32, UUID/IPv4/IPv6, FixedString(N), Decimal(P, S), Enum8/Enum16
   and canonical DateTime/DateTime64/Time/Time64. W140 now admits canonical
   recursive Array/Map(String,V)/Tuple/legal Nullable schemas, with separately
   bounded physical witnesses. W151 adds bounded declared Variant, W158 adds
   direct declared Dynamic and W159 adds recursive declared Dynamic sites;
   remaining lanes include the timezone profile gap and
   separately qualified physical products. W141 establishes the logical
   LowCardinality prerequisite;
   W142 adds the separately qualified standalone dictionary/index codec.
   W143 qualifies recursive non-floating bulk role binding, flattened
   occurrence schedules and dictionary state integration. W144 qualifies
   raw Float LC transport and measures the distinct INSERT normalization
   boundary. W145 now qualifies shared physical LC role binding under explicit
   default-LC/BASIC-Map profiles. W146 admits declared Object LC with independent
   complete parts and selected public consumers within its finite certificate.
   W147 adds the paired logical Variant prerequisite without widening these
   persisted consumers. W148 implements generic BASIC bulk discriminator/
   sparse-arm scheduling, LC occurrence counts and empty-arm mark replay;
   its separate stock count/lane falsifier is executed within the W148 scope.
   W149 qualifies ordinary recursive physical binding, both String profiles
   and LC-bearing sparse arms using borrowed stock envelopes. W151 separately
   qualifies declared Object Variant with independent complete parts and
   shared public consumers. W152 preserves the nominal `Dynamic(max_types=N)` cap; W153 adds
   the paired generic logical actual-type/value grammar. W154 adds paired
   actual per-occurrence structure streams and normalized role/site planning.
   W155 now pairs generic Dynamic normalized bulk values and complete mark-grid
   scheduling over that actual state. W156 adds a separate actual-roster
   physical binder and finite borrowed-envelope qualification. W157 now
   preserves statistics offsets in the paired structure owner for metadata
   marks; ordinary value K+1 grids cannot replace that boundary. W158 binds
   exact metadata streams and retains their first parse results, integrating
   direct per-typed-path actual plans with paired storage ownership and
   independently authored complete parts plus stock ATTACH/CHECK/full/middle
   literal tests. W159 extends that retained-site law to recursive declared
   Dynamic with independent complete Array/Tuple/Map parts. Next characterize
   broader JSON physical products before widening those consumers. Keep default
   no-roster consumers and unqualified profiles closed.
   Neither the cap nor Object's inferred-path policy substitutes for that roster.
   Broader layout/type products remain separate.
   Reuse existing leaf owners only
   after bounded declaration parsing, semantic parameter identity and
   independent physical qualification.
   Require independent native and library parts, asymmetric bytes/RowBinary
   and actual stock CHECK.
   Address parameterized/recursive field grammar and semantic identity, then
   widen layouts with their own stock-generated and library-owned evidence.
   Object declarations retain the stock maximum of 1,000 typed paths.
3. Expand remaining paired type/profile and MV/projection frontiers.
   W164 closes the raw UInt128/256, Int128/256 and BFloat16 numeric lane.
   W168 closes the bounded String/FixedString lane for four canonical functions
   with scalar/outer Nullable shape. W169 closes the canonical Decimal lane
   under its separately measured function/result-type law. W170 closes the
   canonical six-family temporal lane for any/anyLast/min/max under its separate
   construction law and finite paired physical witnesses. Other SAF functions,
   children, parameters, aliases and recursive products require their own
   source/result-type laws and independent complete-part qualification.
   W171 closes the bounded unflattened nominal Nested storage lane using
   existing ragged Tuple/scalar owners, including explicit table/offline
   consumers. W172 pairs nominal Nested binary descriptors/values/ordinary
   bulk with explicit specialized-product guards. W173 pairs explicit flattened
   shared-offset part reading/writing for direct leaves. W174 closes the explicit
   typed table/offline consumer lane for that exact profile; implicit discovery,
   specialized Nested products and general schema binding remain unresolved.
   W175-W177 close the three exact scalar Count state signatures through
   logical codecs, parts and consumers, not the broader AggregateFunction
   state family. A stored-value wrapper does not certify aggregate execution.
   W223-W227 add finite Sum/Avg families and recursive static/Variant/Dynamic
   composition; W237 adds Min/Max and W255 adds bare-integer bitwise states.
   Remaining state families, admission shells and physical products still require
   distinct source laws and native witnesses, not a generic opaque-blob fallback.
   For MV/projections, prioritize declaration/dependency/TO-target inspection
   and compatible projection storage, not adding a SQL functions/joins engine.
   W256 and W289 qualify precomputed Wide and Compact projection publication.
   W257 and W286 qualify one-part caller-run transformations into schema-bound
   detached Wide and Compact targets. W287 and W288 check selected projection
   manifests and qualify mixed Wide/Compact child reads. W290 combines these
   paths for plain projection declarations. W291 through W294 qualify
   aggregate projections with one or two plain UInt64 group keys, `count()`, and
   UInt64 `sum(value)`, `min(value)`, and `max(value)` states in Wide children.
   W295 through W297 qualify the same states in Compact MRK4 children with
   one or two UInt64 group keys. W298 generalizes the number of UInt64 keys
   in the aggregate children. W299 qualifies compressed adaptive marks and
   W300 and W301 qualify compressed primary indexes for Wide and
   Compact aggregate children respectively.
   More group key and state types, general key and
   partition derivation, additional projection declarations, and bounded
   output appenders remain open.
4. Only then reopen memory/performance work. No current claim of stock-reader
   speed parity or a quantified percentage of complete ClickHouse support.

## Source reference

W286 through W301 compare the relevant MergeTree paths against the pinned shallow
revision `0ca8150d9b1d0886edb2e3b4ab65eebb768d0357`. Native interoperability
uses the separately pinned official full executable of ClickHouse
`26.10.1.1201`. The feature evidence records both identities.

[ClickHouse source reference](CLICKHOUSE_SOURCE_REFERENCE.md) records earlier
snapshots and the bounded comparisons for types, metadata, and serialization.
Refresh source and native evidence for any layout or runtime changes.

This summary becomes stale when source admission, facade dispatch, the tested
runtime/profile or the architecture boundary changes. Refresh it from the
linked owners/frontiers and rerun the affected gates; do not promote a guard or
logical codec into full part support based on this summary alone.
