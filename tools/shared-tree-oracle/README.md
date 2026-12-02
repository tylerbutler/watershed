# SharedTree interoperability oracle

This development-only package runs actual Fluid SharedTree code. It is not a
production dependency. The runtime gate tests DDS-level native outbound and
replay. The summary gate checks fresh full-hierarchy artifacts on both native
targets and, in its focused service mode, actual native publication and
continuation by fresh clients.
The `client:interop` gate uses the checked SharedTree runtimes of both native
targets with a byte-transparent, per-client TCP gate to exercise reconnect.
Its test-only driver accepts raw schema and operation fixtures. The canonical
application API has separate typed, two-target regression coverage.

The [client compatibility matrix](../../docs/shared-tree-client-compatibility.md)
inventories the full pinned upstream surface and distinguishes implementation,
proof, and collaboration impact. The generated profile's feature arrays remain
the frozen interoperability contract, not a complete API inventory. Broad
labels such as `pending-state-disk-recovery` and
`richer-typed-handle-consumers` do not negate the accepted pending-tree
checkpoint and typed-facade slices; the matrix records their exact boundaries.
Gate source and workflow definitions describe reproducible checks, while dated
acceptance records establish which checks actually ran.

The public collaboration test uses an in-memory service. The source capture uses
upstream's deterministic DDS test runtimes. Container fixtures use complete
upstream containers on the local upstream service, with the same runtime
configuration as the separately verified real Floodgate preflight.

## Reference

| Item | Pin |
| --- | --- |
| `fluid-framework`, `@fluidframework/tree`, `@fluidframework/local-driver` | `3.1.0` |
| Other direct Fluid client dependencies | `3.1.0` |
| `@fluidframework/server-local-server` | `7.0.1` |
| Source tag | `client_v3.1.0` |
| Source commit | `c3c5bf0ecd313362e83fe8a02b7d39e7e0736960` |
| Source package manager | `pnpm@11.15.1`, from the pinned manifest |
| Source Node requirement | `>=22.22.2` |
| Floodgate source commit | `0eb493fc46d1bb9baf1151a6ccdde93544e057e7` |

The release uses Node-only test tooling. Its dependencies and build outputs stay
under the ignored `.reference/` directory. The npm lockfile covers this package's
published dependencies; the pinned upstream lockfile covers its source build.

## Run

From the Watershed repository root:

Use the Gleam/Erlang versions in `mise.toml`, Node 24, pnpm 11.13.1, and `just`.
Install the root transport dependencies and the separate oracle dependencies
from their lockfiles:

```sh
pnpm install --frozen-lockfile
npm --prefix tools/shared-tree-oracle ci
npm --prefix tools/shared-tree-oracle test
just shared-tree-test
```

Use npm for the oracle's dependencies, not pnpm. If installations have been
mixed, run `npm --prefix tools/shared-tree-oracle ci` again. Loading duplicate
dependency copies consumes extra deterministic entropy and changes fixture
identities even when package versions match.

The Node tests register temporary-directory cleanup before fixture setup and
remove their own fixtures when a test passes, fails, or cannot finish setup.
The cleanup regression tests run fixture tests with an isolated `TMPDIR` and
check that they leave no files behind. Acceptance artifacts under `.output/`
remain available for diagnostics and replay.

The native recipe executes both complete file-selected SharedTree suites,
storage/facade coverage, and the owned HTTP/bootstrap/creation smokes. It needs
the root Node transport dependencies, but no Fluid SDK, upstream source build,
or live service. The oracle Node tests also check the recipes and require `just`.

Prepare and verify the pinned source before regeneration or service acceptance:

```sh
npm --prefix tools/shared-tree-oracle run source:prepare
npm --prefix tools/shared-tree-oracle run source:verify
npm --prefix tools/shared-tree-oracle run source:capture
node tools/shared-tree-oracle/source.mjs compression-capture tools/shared-tree-oracle/.output/compression-source
npm --prefix tools/shared-tree-oracle run codec:interop
npm --prefix tools/shared-tree-oracle run runtime:interop
npm --prefix tools/shared-tree-oracle run summary:interop
npm --prefix tools/shared-tree-oracle run summary:interop -- --service floodgate --local
npm --prefix tools/shared-tree-oracle run client:interop -- --local-floodgate
just shared-tree-compression-interop
just shared-tree-interop
just shared-tree-lifecycle-interop
just shared-tree-recovery-interop
just shared-tree-alias-interop
```

The alias gate publishes cyclic map graphs with a fresh SharedTree, checks
upstream/native claim races, then summarizes natively and reloads through both
readers. Its 16 cells cover both native targets: success, conflict, and
unaccepted or accepted-before-disconnect claims for fresh datastores,
already-published datastores, and retries after a conflicting claim published
the graph. Alias-only reconnects must settle without changing datastore
identities or leaving pending submissions. Evidence remains under
`.output/aliases/<run-id>/`; the manual interoperability workflow runs the gate
and preserves that directory.

The recovery gate kills a native writer with `SIGKILL` after storing a pending
checkpoint on disk. It restores that file in a fresh JavaScript or BEAM process,
checks a peer edit made during the outage, and continues allocating IDs and
editing. Its 32 cells cover each writer/reader target pair in eight modes:
unsent moves, accepted-before-crash moves, accepted edits newer than the saved
checkpoint, and five intervening-reconnect cases. The latter accept the full
saved prefix, accept only its first submission, accept a later insertion, or
delay full or partial acceptance until another peer edit sequences. That delay
checks a resubmission authored at an older sequence than the latest replayed
edit.

Accepted work must produce no recovery resubmission. Partial acceptance must
produce exactly one suffix submission, and the restored runtime must preserve
literal array contents and drain its pending queue. Checkpoints and transport
evidence remain under `.output/recovery/<run-id>/`; the manual interoperability
workflow runs the gate and preserves that directory.
The eight delayed cases also store a pending continuation, kill the restored
runtime, and restore again on the original writer target. Full-acceptance
checkpoints must retain a rollback destroy. The second recovery must acknowledge
the accepted continuation without resubmitting it, then allocate and edit again.

The M7 lifecycle discovery probe runs separately from the existing source
batches, so it cannot change their deterministic ID stream:

```sh
node tools/shared-tree-oracle/source.mjs lifecycle-capture \
  tools/shared-tree-oracle/.output/lifecycle
```

It captures five cases: handle leaves, live channel attachment,
cross-datastore attachment, transaction/branch binding, and retained handles.
Each observation names raw serialization, message, or summary evidence and the
capture records the injected source digest. Corpus regeneration includes these
cases. The generated manifest registers all five native semantic runners on
JavaScript and Erlang, and the supported profile records the exact lifecycle
service boundary.

The `handle-leaves` input contains per-edit stored schemas, initial typed roots
and root/object/map/array edits whose observed outputs use the same `/B/child`
handle. Required and optional root edits use handle-root schemas, not the
object-root codec schema. It also includes the exact tagged handle value and
replayable nonincremental and schema-aware FieldBatch V2 payloads with decoded
values. Its observations resolve distinct handle wrappers through `get()`,
resolve the same relative channel name from two live datastore contexts, and
resolve a percent-escaped marker to a real channel. Serializer outcomes for
malformed, unknown, pending, external, traversal, and invalid-escape markers
remain separate from tree assignment and native-profile refusals.

The live-channel and cross-datastore cases include actual initial
snapshot/blob/protocol/compressor bytes under `input.decoderInput`. Its
`sessions.writer` preserves the initial ongoing compressor and session, and
`runtime` declares the map/tree registry and root entry point. Each positive
scenario's cumulative typed `commands` start from that initial document;
`replay.prefixEndSequenceNumber` selects an inclusive checkpoint from the
gap-free `deliveryPrefix`. Creation, initialization, local edits, serialization,
completed transactions and settlement use explicit arguments, not prose.

A distinct upstream receiver resolves each positive graph, including nested,
self, channel-cycle and cross-datastore-cycle targets. The `receiver-graph`
records contain actual target types/data and cycle instance comparisons.
Validation decodes the attach headers/forests and reference operations, then
compares those checkpoint graphs with commands and receiver records. It checks
the declared datastore package and actual channel membership. It is a bounded
evidence decoder, not another runtime. The active-transaction scenario has its
own document input and a `preflight-refusal` native boundary; upstream's poisoned
views and submitted failure transport remain measured evidence, not a native
submission recipe.

Transaction/branch and retention cases now use the same initial document
format. Their cumulative commands include rollback, nested transactions,
named checkout fork/merge/disposal, revertible acquisition/use/disposal,
peer edits, and named summary publication/load. Each `history-checkpoint`
records the writer and actual receiver tree, resolved attached targets,
unattached local targets, branch state, and ongoing compressor.
`checkpoint-tree` records provide a separately decoded live forest.
Nonpublishing branch and rollback checkpoints preserve explicit empty
transport slices.

The transaction stages show local handle edits before attachment or transport.
Rollback restores the prior tree reference while preserving local compressor
advancement; an independent target-map edit survives tree rollback. Stage
event counts stay unchanged until outer commit. A receiver changes connection
ID when its first target edit
promotes it from read to write mode; `sessions.receiverClientId` and
`receiverWriteClientId` preserve both measured identities. Undo restores the
prior reference, auto-disposes the original revertible, and leaves the peer's
target edit intact. History validation decodes the captured nested optional
and sequence edits and revision-keyed undo refreshers. It also checks summary
proposals/acknowledgements and compares published map/tree bytes with their
sequenced checkpoint, including the fresh-client continuation.

Every history checkpoint also records actual local/remote events and local
settlements. Local changes carry stable revisions and inverse-factory
availability; remote events carry neither local changes nor factories.
Branch inverses have measured single-acquisition/event-window errors and
same-handle disposal callbacks, but no branch-only settlement. A serialized
branch channel marker resolves the main document tree rather than its
unmerged checkout. Fresh publication loads do not revive local inverse or
branch stacks.

The transaction case's separate `input.identityReplay` starts another actual
document. Twelve cumulative command/checkpoint pairs create two trees with a
shared compressor, attach them in reverse creation order, interleave detached
and writer/peer edits, undo an original detached edit, and dispose remaining
inverses. Checkpoints include ongoing/summary compressor bytes, cloned local
reservations, real root/checkout/anchor comparisons, independently decoded
summaries, events and lifetime status. Its `identity-transport` record binds
the complete prefix. Validation replays allocations through the pinned
compressor and compares stable revisions across session-space event metadata
and op-space Message V7 commits; it never sorts UUIDs to infer order.

Tasks 1-9 of the
[handles/live-attachment plan](../../docs/superpowers/plans/2026-10-10-shared-tree-handles-attachment.md)
are implemented and accepted locally through the full seven-section service
proof. The five generated cases preserve the checked replay, storage,
identity/event, publication, retention, reconnect, and reload contracts. The
original 63 case files and the pinned source/profile identities remain
unchanged. Task 9 publishes this bounded profile and wires its permanent gates.
The plan records final local acceptance on 2026-10-13: 68 source cases,
1175 BEAM / 1147 JavaScript native tests, 822 unrestricted Node tests,
7 lifecycle sections / 27 reload cells / 300 handle schedules, 18 creation
cells, 300 separate legacy schedules, and the actual two-context checklist
browser gate. The full build, test and lint commands passed. These local
results do not claim a hosted workflow run or completion of the broader M7.

The `just shared-tree-interop` command is the combined SharedTree acceptance gate. It verifies the
committed profile and pinned source, starts an isolated pinned Floodgate,
executes the native corpus on both targets, then runs deterministic object,
map, array, and schema cases; focused reconnect and refusal cases; separate
nine-cell object, map, array, post-upgrade schema, and upgrade-tail schema
reload matrices; and 300 generated schedules across all four profiles. The
recipe uses
`test/fixtures/shared_tree/profile.json` and seed `42`, matching the coordinator's
defaults, so this is equivalent:

```sh
npm --prefix tools/shared-tree-oracle run interop
```

Use an existing pinned Floodgate only when the operator owns its lifecycle and
environment:

```sh
node smoke/shared_tree.mjs --external-floodgate
```

That mode reads the same `FLOODGATE_*` variables as preflight. The coordinator
does not print or write credentials. It writes phase progress to stderr and one
complete, compact JSON result to stdout. Saved report files remain indented;
the CLI does not add another indentation level to their nested evidence.

Each run uses `.output/interop/<run-id>/`. `status.json` records the current
phase. Corpus, preflight, deterministic, reconnect, refusal, object reload, map
reload, and seeded evidence stay in separate artifacts. A successful
`report.json` is published only after every artifact is reopened and validated
and all run-owned clients and the local service are stopped. The report is
evidence only for the exact pinned Fluid release, Floodgate revision, profile
digest, schemas, seed, and schedule count that it records. It is not an
arbitrary Fluid document or service compatibility claim.

On failure, the command exits nonzero and prints the preserved `failure.json`
path. Seeded failures include the expanded schedule and a replay command. Replay
validates the saved profile before connecting, runs against a fresh service,
and cannot produce an acceptance report:

```sh
node smoke/shared_tree.mjs --replay tools/shared-tree-oracle/.output/interop/<run-id>/failure.json
```

Failure injection is limited to run-owned documents and gates. It can delay,
duplicate, disconnect, or inject malformed data for the declared refusal cases;
it does not rewrite valid tree payloads or compute native state. A deeper local
run uses the same coordinator and report validator:

```sh
just shared-tree-interop-deep
```

The normal acceptance gate requires 200 schedules. The generator alternates
the fixed-object and dynamic-map profiles. Map actions keep `path` and `key`
separate, and failure artifacts retain the full action, checkpoint, first
difference path, and replay command. The 7,500-schedule command is optional.

The M2 deterministic catalogue covers independent keys, same-key set/set,
set/delete, nested-object replacement, nested delete/edit, recursive-map
conflicts, reconnect with pending edits, and summary tails. Every same-key or
nested conflict runs in both sequencing orders. Empty, Unicode,
numeric-looking, and prototype-like keys reach the real service.

The map reload matrix uses upstream, JavaScript, and Erlang as writers and
readers. Each writer publishes scalar, null, fixed-object, nested-map,
recursive-map, deleted, empty, Unicode, numeric-looking, and prototype-like
entries. Every fresh reader consumes the selected summary, observes the
post-summary tail, keeps the deleted entry absent, and authors a continuation
that a connected peer observes.

The array reload matrix captures all three fresh readers' loaded repair data
before any reader continues editing. Each reader then authors a continuation
and checks it against an independent peer. Before the next continuation, that
reader waits for its predecessor's acknowledged restoration. Later Tree
operations can advance the minimum sequence number and retire deleted roots, so a later
checkpoint cannot substitute for the selected-summary load measurement.

The generated manifest requires `map-schema-content`, `map-field-algebra`,
`map-history-codecs`, and all four `schema-evolution-*` corpus IDs in the
JavaScript and Erlang native semantic-runner lists.

### Supported schema evolution profile

The M4 claim covers explicit upgrades for initialized object and dynamic-map
documents under strict views:

- add optional object fields;
- widen allowed types for existing object fields or dynamic-map entries;
- change required object fields or the root to optional;
- widen root allowed types;
- add definitions required by those transitions.

The public flow is `open_tree` → `tree_compatibility` →
`tree_upgrade_schema` → strict `resolve_tree`. `open_tree` returns a view-bound
handle even when that view cannot read the current schema. `resolve_tree`
requires `can_view` at that moment. Reads and writes check again, so an old
handle can become unavailable after another client upgrades the schema. A
fresh compatible handle can continue editing, and view incompatibility does
not stop an otherwise valid document.

An ordinary wider view still needs an explicit upgrade. Equivalent upgrades
allocate nothing, submit nothing, and emit nothing. Invalid and outside-profile
requests leave state unchanged. `SchemaChanged(local)` reports visible schema
changes; `TreeChanged(local)` remains the data event. A combined transition
emits the schema event first, after the final state is installed.

Schema and data operations share the sequenced history. A concurrent data edit
can win over an upgrade, leaving the losing commit empty but retained through
acknowledgement. The client can inspect compatibility and request another
upgrade from the new base. Watershed does not merge or retry losing schemas.
Summaries use sequenced schema, forest, history, and compressor state. Pending
local upgrades do not change the snapshot schema.

Application schema versions describe the views chosen by an application. They
do not change the supported Fluid package version. This profile remains fixed
to Fluid 3.1.0 and Floodgate
`0eb493fc46d1bb9baf1151a6ccdde93544e057e7`; `minVersionForCollab: 2.117.0`
is container metadata, not tested Fluid 2.x compatibility.

The local authoring profile is narrower than upstream `can_upgrade`.
Watershed rejects node-kind replacement and other transitions outside the
listed object/map subset even when the upstream repository relation reports a
superset. Staged upgrades, unknown-field adapters, arrays and array schema
evolution, data migration, handle-valued leaves, and additional upstream
versions remain outside this claim.

### Transaction profile

The generated profile publishes `synchronous-single-tree-transactions` and
`stable-node-existence-constraints`. Its transaction contract names the four
pinned source cases: callbacks, constraints, V5 wire data, and retained
history. The service profile and committed profile use the same feature arrays,
and the interoperability loader pins the resulting profile digest.

The fixture driver runs callbacks over the checked JavaScript and BEAM runtime
transaction operations. Typed application transactions use `tree.transaction`
and are covered separately by the canonical API tests on both targets.
Nested scopes on the same tree are savepoints. One successful outer scope with
visible edits produces one native local event, one composed commit, and one
channel operation. Intermediate edits and inner scopes produce no public data
event. An outer abort restores the scope, emits no event, and submits no commit.
A successful no-op also emits and submits nothing.

`NodeInDocument` resolves the selected path to node identity before the
callback. Moves preserve the constraint. Missing or detached nodes prevent the
callback from running. The encoded ModularChange V5 constraint is checked again
after sequencing, so a concurrent removal that sequences first marks the
transaction explicitly violated and suppresses its constrained field effects
on every client.

The profile explicitly excludes asynchronous transactions, cross-tree
transactions, schema upgrades inside transactions, the alpha `noChange`
constraint, transaction metadata, and transaction post-processors. The older
combined `async-cross-tree-transactions` exclusion remains for compatibility.
The undo/redo profile below publishes its own labels without broadening these
transaction boundaries.

### M3 array source contract

The pinned source generator now retains the 29 M1/M2 cases and adds nine M3
cases: `array-schema-content`, `array-forest-delta`,
`sequence-field-editor`, `sequence-compose-invert`, `sequence-rebase`,
`array-modular-algebra`, `array-codecs`, `array-history`, and
`array-invalid`. Regenerate and compare them with:

```sh
npm --prefix tools/shared-tree-oracle run generate
npm --prefix tools/shared-tree-oracle run check
```

The capture confirms that array schemas use an object node with `""` as a
Sequence primary field, and that array messages use Sequence V3 inside the
pinned ModularChange V5 and Message V7 formats. Same-array move destinations
are pre-edit gaps. Compatible cross-array moves preserve hydrated object
identity. Public empty insert, empty remove, and empty same-array move emit no
commit, events, pending edit, revision, or message, although the low-level
editor retains a zero-count Insert mark.

The checked native editor rejects serialized zero-count marks and represents
validated empty insertion as an empty changeset. For that operation only,
`sequence-field-editor` compares `raw.scenarios[].normalizedOutput` while
retaining the actual unchecked source mark in `raw.scenarios[].output`.
Both replay and fixture validation require safe nonnegative indices and local
IDs, with the numeric revision forms used by the source editor. Invalid
operands cannot become an empty success through this normalization.

`array-forest-delta` treats the detached index as an unordered keyed
collection. Source and native observations sort detached entries by source
atom (`major`, with `null` first, then `minor`) before comparison. The
normalizer also sorts named node fields by their UTF-8 key bytes because those
fields are keyed collections. It keeps every atom, field name, and value. It
does not sort root arrays, named fields' children, or other sequence fields.
Retained paths still use the production allocation field ID. Replay probes
separately check the source index's raw revision-group order and the source
node's raw field-key order so normalization cannot replace or obscure that
evidence.

Every M3 scenario now passes its JSON-round-tripped `input` through an exported
source replayer in a second process after capture. That process runs each input
twice without prior revision allocation and requires both results to equal the
captured source output. Sequence and modular inputs carry serialized compressor
state; replay reconstructs the compressor and revision codec from those bytes.
Sequence operands supply their own local IDs. The pinned compose and rebase
functions accept allocator parameters but do not call them. The input records
that contract instead of an allocator watermark or a mutation claim.

Schema scenarios carry the exact selected schema bytes and typed initial
content; the compatibility case initializes and views `objectArrays` on both
sides. Codec scenarios carry Message V7 bytes or complete summaries together
with the authoring or decode compressor context. Decoded modular changes retain
their ordered graph tables, recursive build and refresher content, destroys,
and Sequence marks. Invalid-message scenarios invoke the real source decoder
with a valid control under the same context before the corrupt mark or revision
is checked.

History scenarios carry ordered edit, delivery, acknowledgement, reconnect,
and window-advance actions. Their checkpoints include pending, trunk, and peer
state, full processed envelopes, sequence numbers, and serialized compressor
state. Fixture-provided reconnect identities normalize the source mock
runtime's incidental client IDs, so repeated replay is deterministic.
History observations include decoded pending, trunk, and peer commit changes.
Peer branches reference their shared trunk base rather than duplicate its
commits. The replay check mutates a retained removal count and requires a
different decoded history while the stored forest remains unchanged.
Summary-tail replay includes the starting summary compressors, the tail and
continuation envelopes, and the continuation creation range; observations come
from the restored source history and detached index. A fresh reader authors the
continuation and an independent fresh peer applies both envelopes. Equal-valued
and interior moves still emit commits and change events even when their visible
values do not change.

Pinned upstream removal clamps an end beyond the array length. The planned
native API deliberately rejects that invalid range. The nine M3 fixtures are source evidence only; they are absent from
`nativeSemanticRunners` until input-only runners pass on JavaScript and BEAM.

### Permanent gates

`.github/workflows/shared-tree.yml` runs `SharedTree native` on pull requests,
pushes to `main`, and manual dispatch. It prepares and verifies the pinned
source, runs `just shared-tree-test`, then selects `source.test.mjs`,
`generate.test.mjs`, and `gates.test.mjs`. This named validator boundary does
not claim that the complete Node service inventory runs in native CI.

The native gate runs the full Erlang suite in one Penlight invocation to avoid
repeating project preparation. JavaScript keeps the focused `shared_tree`,
`git_storage`, and `facade_parity` selections.

`.github/workflows/shared-tree-interop.yml` runs only by manual dispatch. Its
`SharedTree interoperability` job prepares and verifies source, builds both
native targets, creates the genuine `.output/source/source-smoke.json` capture,
runs the unrestricted Node inventory with file concurrency one, then runs
the compression, legacy, creation, declared-layout, lifecycle, recovery, and
alias recipes. The compression step uses the separate extension profile; it
does not change the legacy service settings.

Administrators can require the native check in branch protection or a ruleset.
The workflow files do not configure that policy. Both workflows fail on missing
prerequisites; the manual service workflow cannot pass by skipping a target,
corpus, service, or matrix. The coordinator runs the source verification
and fixture regeneration check itself, so CI does not repeat that expensive
check.

| Local command | Scope |
| --- | --- |
| `just shared-tree-test` | Full Erlang suite, focused JavaScript suites, and HTTP smokes on both targets. |
| `npm --prefix tools/shared-tree-oracle test` | Oracle/report/recipe tests. |
| `just shared-tree-oracle-check` | Regenerate from the pinned source and compare committed fixtures. |
| `just shared-tree-compression-interop` | Focused native suites on both targets, extension-corpus check, and twelve default-setting live cells. |
| `just shared-tree-interop` | Real-service object, map, array, schema-evolution, and Identifier matrices plus 300 seeded schedules. |
| `just shared-tree-create-interop` | Eighteen object, array, and Identifier native-creator/fresh-reader cells with continued editing. |
| `just shared-tree-layout-interop` | Twelve declared-layout creator/checkpoint/reader cells with continued secondary-tree moves. |
| `just shared-tree-lifecycle-interop` | Seven non-skipping handle lifecycle sections, 27 reload cells, and 300 schedules at seed 42. |
| `just shared-tree-recovery-interop` | Thirty-two checkpoint crash/restart cells across both targets. |
| `just shared-tree-alias-interop` | Sixteen alias publication, conflict, retry, and reconnect cells. |
| `just shared-tree-interop-deep` | Manual 7,500-schedule acceptance through the same runner. |

The service job uploads `.output/compression/`, `.output/interop/`,
`.output/creation/`, `.output/layouts/`, `.output/lifecycle/`,
`.output/recovery/`, and `.output/aliases/` on success or failure as
`shared-tree-evidence-<run-id>-<run-attempt>`. It includes the hidden `.output`
directory but excludes source checkouts, service databases, and other output
directories. Each runner verifies its own current-run artifacts; an older
`report.json` cannot turn a failed command into success. Cleanup failure also
fails the command. The reports establish separate claims: M1's nine
object-summary cells, M2's nine map-summary cells, Identifier's nine
writer/reader cells, native creation's eighteen creator/reader cells, and the
handle lifecycle profile's seven sections and 27 reload cells.

### Runtime compression acceptance

After `source:prepare` and `source:verify`, capture the pinned compression
source before running the gate:

```sh
node tools/shared-tree-oracle/source.mjs compression-capture tools/shared-tree-oracle/.output/compression-source
just shared-tree-compression-interop
```

The capture writes the ignored `.output/compression-source/compression.json`
input required by the corpus check. The manual workflow captures it too;
the legacy `source:capture` command does not produce it.

This non-skipping gate verifies the generated compression corpus, then starts
its own pinned Floodgate and runs six cases on each native target:
default-threshold compressed traffic, genuinely chunked traffic, HTTP history
catch-up, reconnect with pending native work, native-summary continuation, and
opposite-target restart from a partial peer stream. Raw request/response,
physical sequence, prefix, summary, checkpoint, process, tree-hash, and
settlement evidence stays under `.output/compression/<run-id>/`.

The accepted local run is `a97eb0f7-bc49-4df4-a5e3-b270c355d4c3`: 12/12
cells passed with no skips. It binds compression profile SHA-256
`1c14161270e64cae5ea429a5c3bf69dac0653624d7b0ad4ad4df4ddea026ce7c`,
corpus SHA-256
`d03edfd3fb97e39cde8934e703b44033d07cf40ad81c9e96ba5bb3fd14cb228d`,
probe SHA-256
`9c25674c5dcc06ff9b6fc8049560d1b633fcbce6e29512b02de799df580277c0`,
Fluid source `c3c5bf0ecd313362e83fe8a02b7d39e7e0736960`, Spillway
`25f515cf67027e4b2db2344c3abb2141056e45fc`, and Floodgate
`0eb493fc46d1bb9baf1151a6ccdde93544e057e7`. This is local evidence; no
hosted compression run is claimed.

Native outbound operations remain uncompressed. The extension accepts only
the pinned inbound LZ4 singleton/grouped and per-sender chunk forms, including
empty final chunks and validated `/.chunks` prefixes. Packed/reassembled and
decoded data are each limited to 16 MiB; partial streams are limited to 16 MiB
total, 64 senders, and 128 chunks each. Unmarked packed contents, non-LZ4
algorithms, legacy multi-message compressed arrays, nested compression,
missing prefixes, incremental FieldBatch chunks, and broader snapshot loading
remain outside this profile.

### Handle lifecycle acceptance

```sh
just shared-tree-lifecycle-interop
```

This non-skipping gate starts its own pinned Floodgate and writes
`.output/lifecycle/<run-id>/report.json`, `artifacts.json`, and the referenced
raw evidence. It executes upstream, JavaScript, and BEAM writers for handle
values, channel attachment, declared cross-datastore attachment,
transaction/branch behavior, retention, and reconnect. The reload matrix has
27 writer/checkpoint/reader cells, and the separate schedule section executes
300 generated handle schedules at seed 42.

The profile supports handle-valued tree leaves and detached SharedMap/SharedTree
creation inside an open document. The runtime binds a complete dependency graph
before its referring edit, keeps branch-only bindings local until merge,
rejects target attachment during an active transaction, retains summary and GC
routes needed by undo, and reuses accepted identities through reconnect and
fresh load. It excludes blob handles, arbitrary datastore factories and
layouts, cross-container handles, GC sweep, production
authentication, and broader pending-state durability. The checkpoint gate above
covers a separate, bounded restart-recovery slice; the alias gate covers
native alias publication. The typed application API has its own acceptance plan.

The workflow starts no shared development server. The existing service wrapper
verifies Floodgate commit `0eb493fc46d1bb9baf1151a6ccdde93544e057e7`, allocates a
local port and temporary data, and stops only its owned process. Docker and
service credentials from repository secrets are not required.

### Native container creation

```sh
npm --prefix tools/shared-tree-oracle run creation:capture -- --local-floodgate
just shared-tree-create-test
just shared-tree-create-interop
```

`creation:capture` records the upstream initial-create contract with code
package `watershed-shared-tree`. It preserves the other oracle commands' code
package defaults. This capture is reference evidence, not native creation.
The native initializer builds its own schema/forest indexes, empty history,
compressor, GC routes, aliases, and code quorum. It does not copy captured
container bytes.

`shared-tree-create-test` runs both native targets and the owned HTTP
failure-injection smoke without a live service or upstream npm dependencies.
`shared-tree-create-interop` adds `creation:interop -- --local-floodgate`.
That gate calls the production creation facade on JavaScript and BEAM for the
object, array, and Identifier profiles. It closes each creator and opens fresh
JavaScript, BEAM, and upstream readers from the initial stored summary before
publishing a replacement summary. The Identifier rows prove that a native first
summary contains a generated default and an explicit string, and that upstream
can load and continue the document. The gate also checks edits, peer
observations, native summaries with a later operation tail, and upstream
continuation. A missing creator, reader, service, or evidence cell fails the run.
Run artifacts live under `.output/creation/<run-id>/`; they contain no tokens
or tenant secrets.

The default layout is root alias `root` -> `A`, map `/A/root`, and tree `/A/_C`.
The create request sends the inline application tree and sequence-zero code
quorum to `POST /documents/{tenant}`. Floodgate publishes the initial summary
before returning its assigned ID. The fresh upstream reader uses the same
datastore factory as the object-profile oracle and must accept the logical
`watershed-shared-tree` code package.

This gate covers the pulled-forward native-creation slice of M7 and runs in
the permanent interoperability job. Live attachment is proved by the separate
lifecycle gate. M7 still excludes arbitrary Fluid applications and layouts,
service discovery, production authentication, automatic disk journaling, and a
hosted relay. The checkpoint gate above covers explicit pending-tree files,
including full and partial acceptance across intervening reconnects.

### Declared initial layouts

```sh
just shared-tree-layout-interop
```

This gate creates documents through each production typed facade with named
graph datastores, an initial alias, a child map, a secondary tree, and cyclic
bindings. Fresh upstream, JavaScript, and BEAM readers load the initial
summary and a native-published summary. Each reader inserts, moves, and removes
secondary-tree content; the observing upstream view checks node identity,
and the native writer checks convergence. The primary tree must remain
unchanged. Both native creators and all twelve reader cells are mandatory.

The layout builder preserves `A/root`, `A/_C`, and the `root` alias. Additional
map-root datastores use `org.watershed.shared-tree.m7.graph`; channels can use
independent schemas and share the container's compressor. Complete-graph
validation rejects duplicate or unsafe names, alias/identity collisions,
duplicate map keys, invalid binding sources, and undeclared references before
the request. Creation still sends one POST without starting a runtime.
Arbitrary executable factories and cross-container or blob handles remain
excluded.

**Factory scope decision (2026-10-16):** A general application runtime/datastore
factory and plugin framework is out of scope for now, with no scheduled
milestone. Upstream Fluid supports host-supplied code loaders and registered
factories; our upstream harness uses that mechanism. Native Watershed reads
supported map/tree storage and routing without executing those JavaScript
factories. This does not restrict tree schema declaration or remove the
declared multi-tree graphs above. Revisit factory support if an application
needs it, starting with a narrow adapter or declared-layout extension. See the
[compatibility decision](../../docs/shared-tree-client-compatibility.md#container-factory-scope-decision--2026-10-16)
for the distinction between application factories, stored layouts, and
additional DDS implementations.

Current-run results, initial and edited summaries, final transport/checkpoint
evidence, and failures go under `.output/layouts/<run-id>/`. The report records
the validated profile digest and compatibility pins. The manual service
workflow runs this recipe and uploads that directory on success or failure.

`client:interop` builds long-lived JavaScript and BEAM test clients once, then
creates a fresh upstream document for each schedule. The upstream summarizer
publishes an acknowledged bootstrap summary before the native client loads it.
The native path is `connect` → `resolve_root` → `get(root, "tree")` →
`resolve_tree(document, handle, definition)`; it does not guess a channel
address. The long-lived test clients use the public typed declaration and
facade, then translate their JSON-lines commands at the test boundary.
Its JSON-lines protocol has integer `requestId`, `command`, and tagged tree
values (`string`, `number`, `boolean`, `null`, or an ordered `object` with
`schemaId` and field pairs). It supports `read`, `set`, `clear`, `subscribe`,
`unsubscribe`, `checkpoint`, `await-synced`, `summarize`, `disconnect`,
`reconnect`, and `close`. Replies correlate the ID and include either a result
or an error, the sequence number, and a connection observation. Checkpoints
include typed field values, presence flags, and captured local/remote events;
`await-synced` checks actual runtime status and a requested sequence watermark.

For each of JavaScript and BEAM, the gate requires
`facade-and-summary-continuation`, `accepted-before-ack`, `never-submitted`,
`interleaved-pending`, `detached-repair`, and `repeated-reconnect`. It checks
visible values, pending counts, changed transport IDs, sequenced batch
identity, and upstream continuation. The repeated-reconnect case forwards
the replacement handshake before it pauses inbound catch-up, then checks the
new identity and catching-up phase before dropping that transport. The
deterministic core test covers three rebases without an intervening ack and
acknowledges both retained batches; the live case covers transport interruption.
The detached-repair case compares two separate resubmitted child commits with
their withheld original revisions and batch IDs, then checks each encoded
refresher against the pinned upstream predecessor state. An exact twelve-cell validator rejects
missing, duplicated, stale, skipped, failed, or wrong-profile results. A
missing service, compiler, BEAM executable, or pinned dependency fails the run.
The seeded harness permits one retry only for a native `await-synced`
reconnect failure whose transport is exactly `Timeout` or
`StreamError("Closed")`. Those two failures appeared after many cumulative
connections but did not reproduce against a fresh pinned service. The retry is
not silent: checkpoints and raw gate artifacts record its attempt, error code,
operation, and sanitized message in `reconnectRetries`. A second failure or any
other error still fails the schedule.
The TCP gate forwards unmodified bytes; for these two cases it inspects
WebSocket frame boundaries and decoded payloads to pause after the handshake
and capture withheld submissions. It does not fabricate service messages.
The permanent service job runs this focused gate through the combined M1+M2
coordinator; CI does not repeat it as a separate command.

The default summary gate exports all four input-only `summary-writer-matrix`
persistence states on JavaScript and BEAM. Each exporter decodes the captured
hierarchy, replays the supplied sequenced tail, captures a new summary through
the production core, re-encodes it, and checks the declared continuation edit,
restored root, and sequence.
The coordinator checks the pinned reference, complete scenario IDs, both
targets, hierarchy shape, and snapshot/publication positions. It uses owned
temporary artifacts and rejects missing, stale, or incomplete output.
For each target, it also creates ordinary upstream documents directly from
fresh native retained-history snapshots (including detached branches and a
non-tree tail). The upstream reader must restore the tree, author a new edit,
and have an independent upstream peer observe it. A separate pinned upstream
summary with a 9 KiB split SharedMap value must load and re-encode on both
native targets.

The optional Floodgate mode requires the same local checkout and tools as
`preflight` below. It creates a fresh upstream document, then tests all nine
upstream/JavaScript/BEAM writer-to-reader combinations against published
versions. Each reader opens an ordinary connection, edits, and has a separate
upstream peer observe the change. Native writers publish their own hierarchies
over the existing transport and HTTP storage; the coordinator does not upload
on their behalf. It checks the published commit, protocol snapshot sequence,
and matching acknowledgement separately. This fixed-profile test is not the
wider service scheduling matrix or arbitrary-container compatibility.
It also sets a zero-jitter automatic policy on an ordinarily loaded BEAM tree:
an acknowledged edit must not publish a checkpoint, while explicit BEAM
publication in the nine-cell matrix remains available.

The selected-summary reload matrix in `just shared-tree-interop` also tests
ordinary upstream reference-backed publication. Its upstream writer uses
`fullTree: false`; the gate requires both tree and blob handles in the submitted
summary and checks that storage reuses the corresponding previous-snapshot
object IDs. Fresh JavaScript and BEAM readers must fetch those IDs through
their production storage bootstrap, replay the snapshot's tail, and author an
edit that the upstream peer observes. The reload artifacts retain the submitted
summary, previous and published snapshots, and each reader's HTTP responses.
Native writers still publish full summaries.

Run that reload matrix without the rest of the three-client acceptance run:

```sh
node --test --test-name-pattern='upstream incremental summaries' tools/shared-tree-oracle/summary-interop.test.mjs
```

The focused test starts the pinned local Floodgate service and removes its
temporary artifacts. The combined acceptance run keeps evidence under
`.output/interop/<run-id>/reload/`. These checks cover the declared layouts and
ordinary schema-blob/unchanged-subtree references, not arbitrary container
factories, opt-in incremental FieldBatch chunks, or incremental native writing.

The capture is written to `.output/source/source-smoke.json`. To choose an output
directory, pass an absolute path:

```sh
npm --prefix tools/shared-tree-oracle run source:capture -- /tmp/watershed-tree-capture
```

`source:prepare` installs only the upstream tree's dependency closure and the
workspace root, with `--frozen-lockfile`. It invokes the exact pnpm version
through `npm exec`; it does not depend on the host's Corepack-selected version.
Browser downloads are disabled because this oracle does not run a browser.

The source runner builds upstream's `compile` task and ESM tests, then runs only
the injected oracle with Mocha. It supplies upstream's
`allow-ff-test-exports` Node condition. It does not run the release's unrelated
lint, API-report, benchmark, or snapshot suites.

### Checkout ownership

Preparation checks the exact source commit and package versions. It refuses
changed tracked files, unrelated untracked files, a symbolic-link checkout, and
an injected test whose contents differ from its committed oracle source.

After changing a committed oracle source, refresh only the owned injected files:

```sh
npm --prefix tools/shared-tree-oracle run source:inject
```

This command still refuses changed tracked files and unrelated untracked files.
It replaces only the declared watershed injections, then byte-verifies them.

Only `packages/dds/tree/src/test/watershedOracle.spec.ts`,
`watershedAlgebra.spec.ts`, `watershedForest.spec.ts`, and
`watershedModular.spec.ts`, `watershedHistory.spec.ts`, and
`watershedCodecs.spec.ts`, `watershedIdentifier.spec.ts`, and
`watershedUndoRedo.spec.ts` in that same directory are injected. They must
match `upstream-oracle.spec.ts`,
`upstream-algebra.spec.ts`, `upstream-forest.spec.ts`, and
`upstream-modular.spec.ts`, `upstream-history.spec.ts`, and
`upstream-codecs.spec.ts`, `upstream-identifier.spec.ts`, and
`upstream-undo-redo.spec.ts`, respectively. Do not discard other reference
changes to make verification pass. Avoid code-map queries inside the reference
checkout: their generated cache is an unrelated untracked file.

### Identifier capture inputs

The four Identifier cases are input-only contracts. Each `input` contains
`version: 1`, Schema V2 JSON, an initial tree, fixed sessions, serialized
compressors, delivered ID ranges, and ordered scenarios. The native adapter
must execute `input.scenarios`; it must not read `expected` or `raw`.

Every scenario contains ordered `actions`. Paths are arrays of field keys and
array indexes. Tree values use `{ "schema": "<type>", "fields": { ... } }`.
Tree scenarios start from the exact recorded `initialTree` and
`compressors.initial`. Each raw scenario records the matching input plus the
immediate before and after boundaries. The expected observation is paired with
that execution; it is not an execution operand.
The action records are:

| `op` | Required fields |
| --- | --- |
| `validate-schema` | `schema` |
| `compare-schema` | `from`, `to` |
| `decode-field-change` | `encoded` |
| `construct` | `schema`, `fields` |
| `insert` | `path`, `index`, `value` |
| `set` | `path`, `value` |
| `clear` | `path` |
| `remove` | `path`, `index`, `count` |
| `move` | `from`, `to`, `count` |
| `allocate-id` | `compressor` |
| `deliver-range` | `compressor`, `range` index into `input.idRanges` |
| `encode-field-batch` | `path`, `value`, `purpose`; `originator` for an originator-dependent message |
| `decode-field-batch` | `path`, `encoded`, `purpose`; `originator` for an originator-dependent message |
| `summarize` | `purpose` |
| `load-summary` | `purpose`, `summary`, `compressor`, `session` |
| `apply-tail` | `purpose`, `idRanges`, `messages` |
| `transaction` | nested `actions`; optional `result: "rollback"` |
| `disconnect`, `reconnect`, `resubmit` | no additional fields |

`purpose` is `message` or `summary`. Encoded Identifier data uses
`{ "value": <string-or-number> }`; numeric message values require the recorded
originator. Refusal observations keep the original upstream error separately
from `nativeErrorCategory`, because exception wording is not a parity contract.

The pinned low-level schema APIs accept the captured non-string and union
Identifier schemas. The native profile remains restricted to Identifier object
fields containing `com.fluidframework.leaf.string`; the fixtures record the
upstream acceptance and the native profile restriction separately.

The live profile exercises upstream/JavaScript, upstream/BEAM, and
JavaScript/BEAM authorship pairs. Each author inserts one object with a
generated Identifier and one with an explicit string. The matrix moves those
nodes within and between arrays, replaces a node with a new node that has the
same custom string, and checks `NodeInDocument` constraints against reference
identity. Equal strings do not merge node identity.

Attached Identifier fields are read-only. Callers read them through the normal
tree APIs as strings and replace the containing object when they need another
ID. Custom strings can repeat; the application owns any uniqueness policy.
The document compressor can encode a known ID numerically in an authored
message, where the originator session supplies the op-space context. A summary
has no originator and can use only finalized numeric IDs from its stored
compressor state. Neither decoding nor loading allocates IDs.

The supported Identifier profile excludes handles, incremental FieldBatch chunks,
arbitrary container layouts, `Tree.shortId`, an identifier index, global
custom-ID uniqueness checks, a detached JavaScript-style node-builder API,
and UUIDv5 healing. The full SharedTree profile supports application-owned
revertibles and retains the transaction exclusions described above.

Allocation observations use measured call ordinals and tree paths. For the
attached two-Identifier insertion, the calls are `left[1].firstId`,
`left[1].secondId`, then the revision, with op-space IDs 2, 3, and 4. Numeric ID
sorting is not chronology. Persistence initialization records the nested stack
order separately: `left[1].firstId`, `left[1].secondId`, `left[0].id`,
`child.id`, then the revision.

The checkout excludes upstream's generated
`packages/dds/tree/src/test/snapshots/output/` directory. The release contains
snapshot filenames that differ only by capitalization, which collide on the
default macOS filesystem. No upstream source or algorithm is excluded or
modified.

### Failure behavior

Package mismatches, source changes, build failures, a failed source test, zero
tests, missing output, and incomplete captures all fail the command. A capture
is generated in an owned temporary directory and published only after validation
and another source-integrity check. Failure leaves any earlier capture intact;
an earlier file is not evidence that the failed invocation succeeded.

The Node tests cover these guards, including a producer subprocess that exits
nonzero and a producer that writes no case.

## Source smoke format

The smoke case initializes a number root, queues concurrent replacements from
two clients, records their pending values, and delivers the actual upstream
messages in order. It captures the settled values, full DDS summary, compressor
bytes, compressor format header, and selected codec dependency graph.

At the pinned commit, the explicit `minVersionForCollab` of `2.117.0` produces:

| Codec | Version |
| --- | --- |
| Message and EditManager | 7 |
| SharedTreeChange and ModularChange | 5 |
| Forest payload, Schema, DetachedFieldIndex, FieldBatch | 2 |
| Forest index metadata wrapper | 3 |
| Value and Optional fields | 2 |
| Sequence fields | 3 |
| Forbidden and Identifier fields | 1 |
| ID compressor serialization | 2 |

These values come from the captured codec graph and compressor header, not from
the npm major version. The raw message list includes ID allocations. The summary
is a DDS summary, not a complete Fluid container summary.

`schema.mjs` defines the M1 fixed-object schema and the M2 `MapRoot`,
`DynamicMap`, and `MapPoint` schema. Its tree-only `rootStore` is an oracle
health check. The service profile creates a real SharedMap bootstrap channel
with a `"tree"` handle and selects the object or map tree schema for each
scenario.

## Real-service preflight

Install Watershed's root npm dependencies as well as this package's dependencies.
The native JavaScript probe uses the existing optional Phoenix peer dependency.
Gleam and Erlang must be on `PATH`; Docker is not required.

```sh
npm --prefix tools/shared-tree-oracle run preflight -- --service floodgate --local
```

The local runner verifies an owned Floodgate checkout at the pinned commit,
exports its Erlang shipment, and starts that shipment on a loopback port with a
random test credential and an isolated Shelf/DETS data directory. It checks
server health before connecting. It stops its own Erlang process and removes its
own data directory on completion. The Git bare-repository exception needed by
Gleam's Git dependency installer applies only to that build subprocess, not to
the user's Git configuration.

For an already running instance of the pinned server, omit `--local` and provide
`FLOODGATE_JWT_SECRET` and `FLOODGATE_REVISION`. `FLOODGATE_HTTP_URL` defaults to
`http://127.0.0.1:3000`; `FLOODGATE_SOCKET_URL` defaults to the same address, and
`FLOODGATE_TENANT_ID` defaults to `fluid`. The operator must ensure that a remote
instance actually runs the supplied revision. The current BEAM probe targets
the selected plain-HTTP development profile, not an HTTPS deployment.

The command must complete all of these operations:

1. Create and attach an upstream container with a real SharedMap root channel
   whose `"tree"` entry is a SharedTree handle.
2. Load a peer and exchange edits in both directions.
3. Use a dedicated upstream summarizer client to upload and publish a full
   summary; match the acknowledgement to the stored document head.
4. Read every sequenced message through the official delta-storage API, in
   sequence order, and fetch every blob of the published snapshot.
5. Close the original clients, reload the published state in a fresh client,
   and acknowledge another edit.
6. Join that same document over Phoenix using Watershed's JavaScript transport
   and its BEAM Aquamarine transport. Both use the existing Gleam connection
   decoder and must identify the exact published summary.

The native probes verify the transport and summary-discovery path only. They do
not load a tree into Watershed or claim native tree-edit interoperability.

Successful output contains `result.json`, `profile.json`, and `capture.json`
under `.output/service/`. `--output <absolute-directory>` selects another
directory. Failure names its stage, exits nonzero, and publishes no new success
result. Credentials and authorization headers are not part of these artifacts.
The committed profile is `test/fixtures/shared_tree/profile.json`.

### Observed profile requirements

The stock Routerlicious driver uses Socket.IO; both native targets use Phoenix
against the same Floodgate document and storage. Discovery and whole-summary
upload are disabled. RestLess is enabled. The delta URL must be
`/deltas/{tenantId}/{documentId}`: attach replaces the final URL segment with
the server-assigned document ID. The superficially similar
`/documents/{tenantId}/{documentId}/deltas` route breaks that rewrite.

Runtime ID compression and grouped batches are enabled. The frozen legacy
profile disables wire compression through its supported infinite threshold,
which also prevents chunked ops; JSON records that threshold as the string
`"Infinity"`, not `null`. The separate inbound compression extension uses the
pinned defaults: LZ4 at 614400 bytes and 204800-byte chunks. It does not change
the server, driver, legacy profile, or native outbound behavior. Interactive
clients disable automatic summarization; the dedicated summarizer uses
`disableHeuristics` and publishes on demand.

The actual summary contains runtime format 1, document schema 1, ID compressor
format 2, and GC metadata version 3. GC sweep is disabled, but GC metadata cannot
be omitted: Task 13 must preserve it. The profile records the observed full blob
paths, including protocol data, aliases, recent batches, datastore metadata,
bootstrap map, and tree indexes.

The pinned server logs warnings for some Socket.IO control packets and logs
`Failed to eval` during SIGTERM shutdown. These messages were observed even on
successful preflights; the command's stage assertions and exit status determine
the outcome.

## Conformance corpus

After installing and preparing the pinned source:

```sh
just shared-tree-oracle
just shared-tree-oracle-check
gleam test --target erlang -- --filter shared_tree
gleam test --target javascript -- --filter shared_tree
```

`generate` produces all 46 named cases under `test/fixtures/shared_tree/cases/`
and their manifest. `check` regenerates them in an owned temporary directory and
compares the complete file set and every byte without changing the fixtures.
Missing files, extra files, incomplete observations, and changed outputs fail.
Negative cases can print upstream `Failed Assertion` diagnostics; the enclosing
test must catch the specific refusal and verify its recorded outcome.
The real-service `profile.json` is independently generated by preflight; corpus
generation preserves it and checks its codec and compressor selection against
the source capture.

Source cases use upstream DDS runtimes, field algebra, forest application, and
ID compressors. Container cases use the real upstream loader, runtime, driver,
SharedMap bootstrap, and SharedTree. They include actual grouped envelopes,
pending-local-state strings, hierarchical summaries, original base64 blob bytes,
and sequenced history. The local service is not evidence of server compatibility;
that is the separate Floodgate preflight's job.

The isolated producer subprocesses use seeded entropy and a fixed `Date`. Only
the container producer freezes the performance clock, after imports finish:
upstream benchmark imports calibrate that clock and require it to advance.
Real timers and an external process timeout still bound container failures.
No identities are removed, renamed, or sorted. The preload refuses an unmarked
process and is never loaded by the real-service preflight.

All producers and validators finish before publication. Each complete case file
is replaced by rename, then the manifest is replaced last; the fixture directory
is never removed. This is not a transactional switch of the whole corpus. If
publication is interrupted, rerun generation and `check` before using it.

The Gleam reader validates manifest membership, canonical paths, pinned
identities, and nonempty observations on both targets. `assert_case` gives only
`input` to a runner and compares its complete result with `expected`, including
the first differing JSON path on failure. Necessary initial state and replay
bytes therefore live in `input`; `raw` preserves supporting evidence. Tasks 4
and 5 add the native `id-ranges` and `schema-validation` runners on both targets.
Task 6 adds the input-only `forest-delta` runner. The foundation wave adds
`field-compose-invert-rebase`, `modular-nested-algebra`,
`container-foundations`, and `summary-foundations`. Task 9 adds the input-only
`history-reconciliation` runner. Task 10 adds the input-only `tree-codecs`
and `tree-kernel` runners. The runtime fixture adds input-only
`bootstrap-map-handles` and `batched-commits` runners. All twelve cases are registered on both targets. The input-only `summary-tail`
semantic runner and fresh document-summary artifact gate now cover complete
document restoration and native capture; the separate service mode covers
published writer-to-reader persistence.

### Complete summary restoration inputs

`summary-writer-matrix.input.persistenceStates` adds four whole-container
snapshots with contiguous operation tails and explicit continuation edits.
The corresponding upstream observations are separate in
`expected.persistenceObservations`; a native runner must not read them.

| State | What the snapshot exercises |
| --- | --- |
| `initial` | Empty tree history at a nonzero document sequence. |
| `concurrent-detached` | Concurrent parent replacement and child editing, retained detached fields, trunk commits, and peer branch bases. |
| `after-peer-leave` | Changed protocol membership, grouped edits, a bootstrap-map handle, and a later summary number. |
| `after-nontree-tail` | Document progress beyond the tree's retention watermark, after sequenced bootstrap-map edits. |

Each snapshot is published by upstream and loaded by a fresh upstream reader.
That reader authors a continuation, and another client must observe it. These
are restoration inputs, not evidence of native document loading or publication.
The existing `tree-codecs` inputs additionally cover retained initialization
schema changes and a peer branch with nonempty commits.

### Schema evolution source contract

The four `schema-evolution-*` cases pin the Milestone 4 contract:

| Case | Captured contract |
| --- | --- |
| `schema-evolution-compatibility` | The ten application schemas, an attempted upgrade for every profile, full root snapshots before and after each attempt, and raw-schema probes for metadata, duplicate keys, ordering, unused definitions, and required cycles. Every refusal-matrix entry retains the compatibility report, measured attempt result, and either `upstream-refusal` or `m4-profile-exclusion`. |
| `schema-evolution-algebra` | Lossless schema and data operands, the consecutive `v1` → `optional` → `object-union` schema transitions with their revisions, ordered outer composition and inversion, schema/data and schema/schema conflict rebases, empty operands, and inverse-schema encoding refusal. |
| `schema-evolution-history` | The 19 required causal, concurrent, acknowledgement, rollback, reconnect, summary, and historical-schema scenarios. Each scenario includes executable actions, actual sequence metadata, compressor/session state, and peer-branch revisions. The focused observations include a schema acknowledgement with dependent work still pending, the losing author's `Extra` content and post-conflict state, accepted-op replay, a reopened peer view, and the loaded summary plus replayed tail. |
| `schema-evolution-codecs` | Old and new Schema V2 bytes, schema-bearing Message V7 evidence, empty outer commits, pending-summary evidence, and a direct decode of the original nonempty historical data change while inbound processing is paused and the receiving tree visibly uses `optional`. |

The source capture is grounded in these pinned files under
`packages/dds/tree/src/`:

- `shared-tree/sharedTreeChangeFamily.ts`
- `shared-tree/sharedTreeChangeCodecs.ts`
- `feature-libraries/schema-edits/schemaChangeCodecs.ts`
- `simple-tree/api/schemaCompatibilityTester.ts`
- `simple-tree/api/discrepancies.ts`
- `feature-libraries/modular-schema/comparison.ts`
- `feature-libraries/modular-schema/isNeverTree.ts`
- `feature-libraries/optional-field/optionalField.ts`
- `shared-tree/schematizingTreeView.ts`
- `shared-tree/treeCheckout.ts`
- `test/shared-tree/sharedTreeChangeFamily.spec.ts`
- `test/shared-tree/treeCheckout.spec.ts`

The pinned source distinguishes compatibility from the supported Watershed
profile. Narrowing, adding a required field, and changing an optional field to
required are upstream refusals. Object-to-map replacement, sequences, and
handles can satisfy the upstream repository-superset relation, but M4 does not
author or apply them; the corpus labels them `m4-profile-exclusion` while
preserving the upstream acceptance result and full compatibility discrepancies.

Historical data must be decoded with the schema at its branch or commit
authoring point, not only the current visible schema. This lets the outer
schema-conflict rule drop a valid losing change instead of rejecting its bytes
early. The historical scenario sequences the peer ID allocation first, pauses
inbound processing, upgrades the receiving view to `optional`, and decodes the
still-unapplied `v1` data message before inbound processing resumes. When a
schema-bearing branch loses, rollback restores the earlier active
schema but keeps detached repair content and its historical schema context.
Pending empty conflict commits remain available for normal acknowledgement and
deduplication. Initialization history continues to identify `EmptySchema`
before the first application schema.

The last state matters: `SharedTreeCore.processMessages` advances the tree edit
manager's minimum sequence only when it processes tree envelopes. A summary can
therefore contain trunk commits older than `.protocol/attributes`'s minimum
sequence. A native loader must not reject or prematurely evict that history.
The document snapshot point is also not the sequence of its last tree commit.

The production conversion must follow these pinned-source contracts:

| State | Source and ownership rule |
| --- | --- |
| Tree history | `shared-tree-core/editManager.ts`: restore the trunk first, then each peer branch from its recorded base. `"root"` denotes the new sentinel, not a UUID. Summary generation trims according to the tree's own retention state. |
| Detached index | `core/tree/detachedFieldIndex.ts` and `util/idAllocator.ts`: `maxId` is the last allocated root ID; the next allocation is `maxId + 1`, even when no detached entries remain. |
| Loaded repair lifetime | `shared-tree/treeCheckout.ts`, `load()`: associate loaded detached roots with the restored trunk tip so later trimming can reclaim them. Leaving every latest-relevant revision absent changes retention. |
| Compressor | `containerRuntime.ts`, `addContainerStateToSummary`: serialize without local state. The document owns it; individual tree snapshots do not. |
| Runtime metadata | `containerRuntime.ts`, `addMetadataToSummary`: preserve creation metadata, advance the summary-attempt number, and derive the last processed message and document schema. Explicit schema control uses `message: {sequenceNumber: -1}` plus `lastMessage`. |
| Batch identities | `opLifecycle/duplicateBatchDetector.ts`: persist `[sequenceNumber, batchId]` pairs. On an inbound batch, remove entries strictly below its minimum sequence, then detect duplicates using the effective batch ID. |
| Protocol | `container-loader/src/protocol.ts`: restore full quorum members, proposals, values, and snapshot attributes. A hashed membership list alone cannot reproduce this state. |
| Routes and GC | Container aliases, datastore/channel metadata, and `gc/__gc_root` describe the graph at capture. Preserve immutable configuration, but regenerate changed routes and retain relevant unreferenced timestamps; disabling sweep does not permit omitting GC. |

Tree source paths above are relative to `packages/dds/tree/src/`; container
runtime paths are relative to `packages/runtime/container-runtime/src/`. All
references use the pinned source commit, not the currently released package.

### Transaction source contract

The four `transaction-*` cases pin the synchronous transaction foundation:

| Case | Captured contract |
| --- | --- |
| `transaction-callbacks` | Object set/delete, map set/delete, array insert/remove/replace, and same-array and cross-array moves are immediately visible to callback reads. Every success, abort, nested, no-op, and invalid-edit result records final node identifiers, retained detached content, history, and exact compressor/allocation bytes. The invalid-edit case performs and reads a valid edit, attempts a negative-index array removal through the public simple-tree API, captures the exact error, and explicitly rolls back. Tree, identity, summary compressor, history, event, commit, and message state are unchanged. The pinned runtime advances its ongoing local compressor state, but emits no allocation range. A successful outer scope produces one commit and one public `changed` event after the final state is installed. Intermediate edits, inner scopes, aborted scopes, no-op scopes, and failed scopes produce no public event. |
| `transaction-constraints` | `nodeInDocument` follows node identity through same-array and cross-array moves. An already-detached node prevents callback execution. A concurrent removal that sequences first records one explicit violation, suppresses the constrained field edits on both clients, converges, and retains the required created builds. |
| `transaction-wire` | The fixture input contains executable nonviolated and explicitly violated Message V7 bytes, the compressor and codec context, and compose, invert, and rebase operands. The bytes cover nested paths, duplicate constraints, builds, refreshers, revision information, and the SharedTreeChange V5 and ModularChange V5 forms. Rebase decodes the captured violated transaction and concurrent removal with the recorded compressor context, then executes on those decoded wire changes and records both operands beside the raw result. Inversion exchanges apply-time and revert-time constraint state; the wire omits internal revert-only constraints. |
| `transaction-history` | A pending composed transaction rebases over a sequenced concurrent removal, records one explicit violation, resubmits once, and acknowledges without duplicate effects. The summary comes from the sequenced peer and excludes pending local work. Fresh runtimes restore that summary-point compressor, finalize the captured tail allocation ranges in wire order, then apply the tail. Replay without those ranges fails. The reader preserves the remaining node identifiers, authors a continuation, and has an independently loaded peer observe the same final state and identities. Every checkpoint records detached content, history, identifiers, and compressor/allocation state. |

Transaction history uses a cross-implementation projection. Data changes keep
stable revisions, field names and kinds, nodes, parents, aliases, builds,
refreshers, destroys, constraints, and the resulting delta. Schema changes use
the pinned Schema V2 codec. Private TypeScript maps, listener tables, and field
kind backing objects are never captured. Submitted and replayed Message V7
objects remain exact wire evidence.

The capture follows these pinned files under `packages/dds/tree/src/`:

- `simple-tree/api/tree.ts`
- `simple-tree/api/transactionTypes.ts`
- `shared-tree-core/transaction.ts`
- `shared-tree/tree.ts`
- `shared-tree/treeCheckout.ts`
- `feature-libraries/modular-schema/modularChangeTypes.ts`
- `feature-libraries/modular-schema/modularChangeFamily.ts`
- `feature-libraries/modular-schema/modularChangeCodecV1.ts`
- `feature-libraries/modular-schema/invert.ts`
- `shared-tree/sharedTreeChangeFamily.ts`
- `core/rebase/types.ts`
- `test/shared-tree-core/transaction.spec.ts`
- `test/shared-tree/treeCheckout.spec.ts`
- `test/simple-tree/api/transactionTypes.spec.ts`

Nested transactions are savepoints within one outer transaction. Inner success
keeps its changes in the outer scope. Inner abort restores its savepoint and
lets the outer callback continue. Only outer success submits the composed
change. Outer abort restores the original state without a commit or event.
The capture records compressor bytes instead of claiming that rollback rewinds
the compressor. The pinned outer-abort probe restores visible node identities
and retains no detached content; the no-op probe also leaves the ongoing
compressor bytes unchanged.

The supported constraint is the stable `nodeInDocument` constraint. It binds
to node identity, not the path used to select the node. Local validation rejects
a detached node before the callback, but the encoded constraint is still
required so rebase can detect a concurrent removal that sequences first.
Created detached content and repair data remain available when that explicit
violation suppresses the transaction's visible field effects.

The transaction suite runs in its own deterministic Mocha process. Importing
the upstream test constructs identities before tests execute, so sharing the
older corpus process would shift existing fixture UUIDs even if the transaction
test ran last.

### Undo and redo source contract

The five undo and redo cases capture the application-owned revertible contract
from the pinned source:

| Case | Captured contract |
| --- | --- |
| `revertible-lifetime` | Local data events expose one factory. Schema and remote events do not. The first listener can acquire the handle; duplicate and late calls fail. Default reversion disposes the handle, `revert(false)` keeps it valid across repeated calls, and disposed handles reject another disposal or revert. |
| `undo-redo-kinds` | One edit followed by undo and redo emits `Default`, `Undo`, and `Redo` in order. Each local event includes the canonical encoded change. Its settlement callback fires once, after sequencing, with `FullyApplied`. |
| `undo-redo-fields` | Object set and replacement, map set and delete, array insert and remove, same-array and cross-array moves, and one outer transaction are reverted from real simple-tree edits. Later unrelated local and remote work stays visible. Overlapping remote edits run in both authoring orders. |
| `undo-redo-constraints` | A retained handle rebases over an unrelated remote edit and over removal of the edited node. The fixtures keep optimistic and settled snapshots, encoded changes, and retained-handle status. Separate pinned probes capture `FullyApplied`, `FullyDropped`, and `NewContentOnly`. |
| `undo-redo-reconnect` | A live handle remains valid across disconnect and reconnect in the same view. Fresh loads of summaries after committed undo and redo contain the committed state and emit no event or factory for the old commit. |

The service and generated profiles publish these support labels:

- `application-owned-revertibles`
- `default-undo-redo-commit-kinds`
- `runtime-local-handle-lifetime`
- `reconnect-with-live-handles`
- `object-map-array-move-transaction-undo-redo`
- `sequenced-commit-outcomes`

They explicitly exclude persisted stacks, schema undo, remote-commit undo,
undo during transactions, cross-tree atomic undo, custom revert metadata,
clone-to-view, and `revertTo`. Shared branches and `noChange` remain excluded
by the full profile.

The manifest records these support labels and all named exclusions with the
case IDs, commit kinds, settlement outcomes, and runtime-local handle lifetime under
`inventory.undoRedoContract`. The injected suite runs in its own deterministic
Mocha process so its identities cannot shift the older corpus.

### Local branch source and service contract

The eight local branch cases are:

- `local-branch-isolation`
- `local-branch-rebase`
- `local-branch-merge`
- `local-branch-transactions`
- `local-branch-undo`
- `local-branch-allocation`
- `local-branch-retention`
- `local-branch-recovery`

Both native semantic runner inventories include all eight. The manifest also
requires the five complete real-service sections: isolation, concurrent edits,
lifetime, reconnect, and the reload matrix. The accepted Task 9 report
`cc306c0d-c744-484b-aa1e-105eb4934ae2` ran 300 seed-42 schedules and the
complete JavaScript and Erlang corpus selections. The permanent validators
reject omitted branch sections, rows, raw publications, settlement evidence,
reload cells, target runners, and stale profile digests.

The service and generated profiles publish these support labels:

- `runtime-local-checkouts`
- `local-fork-rebase-merge`
- `checkout-scoped-transactions-and-revertibles`
- `branch-and-revertible-history-retention`
- `local-branch-reconnect`
- `merged-branch-summary-continuation`

They explicitly exclude shared and persisted branches, branch wire APIs,
branch schema authoring, cross-runtime or cross-tree merge, portable branch
handles and revertibles, and historical checkouts. Local branches reuse the
existing Message V7, SharedTreeChange V5, ModularChange V5, Schema V2, fixed
bootstrap map, and tree channel. They add no branch wire or summary format.

Fork edits use the existing public tree APIs and remain local until merge.
Rebase changes the source, not the target. Merge with source disposal is the
normal lifecycle; preserved-source merge is supported for workflows that need
more edits or another merge. Failed workflows must preserve their primary error
while attempting branch cleanup.

Branch commit subscriptions use application-owned undo stacks and queued
callback dispatch. A local forest edit is not a sequenced settlement. Target
merge commits can settle after service acceptance; source registrations are
checkout-scoped and disposal cancels the outstanding source registrations.
Branches and revertibles pin runtime memory until rebase, disposal, or runtime
close releases it.

Ready-phase rules still apply. Reconnect in the same runtime retains local
checkouts and handles. Fresh summary load restores only merged document state;
it does not restore branches, subscriptions, handles, or application stacks.
Branch schema authoring is rejected atomically. There is no offline or disk
recovery guarantee for unmerged branch state.

### Native runtime interoperability

`npm run runtime:interop` creates fresh pinned upstream containers and gives
each native target the real initial snapshot, server delivery prefix, and its
own connected transport identity. Both targets run the object and array
profiles: five object scenarios and six array scenarios per target. The object
scenarios retain the SharedMap handle set, required-field edit, optional set and
clear, and grouped three-edit batch. The array scenarios insert a range with
duplicate-valued points and a nested array, move both points across arrays,
edit a moved child, remove a range, and submit another grouped insert/move/edit.
Each group carries its ID allocation. The upstream container consumes each outbound
message unchanged at its own checkpoint, resolves the handle, and authors a
continuation edit. The native core then replays the actual server messages,
including its own echoes and the peer's allocation, and checks the final root,
pending count, outer identities, and per-tree sequence positions. A second
upstream container loads the native SharedMap header through its normal DDS
loader and checks integer-key insertion order and handle resolution. The array
consumer also checks the points' distinct identities after both moves and
after the upstream continuation edits one of them. The
coordinator rejects missing, stale, incomplete, or divergent output and
removes only its own temporary directory. This is a local-driver DDS/runtime
test, not native publication of a full Fluid document summary.

### Native codec interoperability

`npm run codec:interop` runs the native exporter on Erlang and JavaScript, then
passes each fresh artifact to the pinned source consumer. The consumer decodes
schema and FieldBatch output, applies native-authored messages, loads native
DDS tree-index summaries, and makes another accepted upstream edit. Array
coverage passes a four-message Message V7 sequence through the native codec,
compares every decoded Modular V5 graph (including post-codec ownership
ranges), and loads both retained-history and full summaries. A source-authored
Modular V5 probe also covers final endpoints, ID overrides, rename, and
attach-and-detach effects through the native Message V7 decoder. A separate
native-authored message sequence performs a counted move and a nested edit.
The source consumer applies both native sequences, returns the actual Message
V7 bytes and compressor state for its own counted cross-array move and nested
edit, and the native runner decodes and applies that continuation. The
summary path also loads a native summary with a nonempty peer branch and checks
the peer commit's full change graph. The coordinator requires all 22 scenario
IDs, compares both targets, rejects empty or stale artifacts, and removes its
owned temporary output.

The FieldBatch writer uses four fixed V2 shapes: a generic node, a field array,
a polymorphic selector, and a constant-null node. Null is stored in the shape,
not the data stream, because the pinned decoder treats a literal data-stream
null as an out-of-bounds value. This is a schema-independent writer, not a
compression optimizer.

This gate proves codec-level interoperability for the selected profile. It does
not add the task 10b kernel, publish complete Fluid documents, run the service,
or satisfy tasks 11-15.

### Field algebra and foundation scope

The expanded `modular-nested-algebra` case preserves its six original encoded
observations and adds input-only structural operations and forest schedules.
It records aliases, node parents, revision allocation, full deltas, and retained
content for nested edits, both parent/child orders, composition, rollback/undo,
revision replacement, pruning, and repair content. Its 60 observations also
cover optional-root set/clear, null versus absence, both nested composition
orders, a delayed child edit after two parent replacements, a child named
`rootFieldKey`, and nested detached-delta traversal. Separate real compressor
sessions supply revision IDs whose numeric order differs from their UUID order;
the native boundary must use that explicit context. The late modular
capture runs after the forest capture without registering another Mocha test,
which would change the deterministic entropy consumed by earlier captures.

The original synthetic alias fixture exposes one pinned-upstream refusal:
revision replacement leaves a dangling child reference, and delta conversion
throws `0x9ca`. The oracle checks that exact failure; it does not turn arbitrary
exceptions into expected results. Real composed nested edits are separate
positive cases. Both native targets replay the complete expanded case from
`input` alone. The pure schedules cover nested editing and algebra, not history,
reloads, or runtime interoperability. The lifecycle cases remain unregistered.

### History reconciliation scope

`history-reconciliation` records 16 schedules from the pinned `EditManager`.
They cover local acknowledgement, stale peer branches, multiple pending edits,
same-field and parent/child conflicts in both orders, same-sequence inner
positions, non-tree sequence gaps, minimum-sequence trimming, settled snapshot
restore, accepted-before-ack replay, never-submitted work, detached repair
content, and compressed revision order that differs from UUID order.

The native runner builds every observation from `input`. Reconciliation uses an
explicit state-threaded rollback allocator; each allocation carries the stable
revision and the complete checked identity order in force at that point.
Snapshots reject pending local commits and restore only validated settled
history. Resubmission is pure: it preserves pending revisions, adds repair
content per commit, and rejects duplicate, missing, or extraneous repair data.
This scope does not by itself add production history codecs, a document kernel,
runtime facades, transport behavior, or summary publication. Those boundaries
are covered by their later profile slices and gates.

`tree/change` supplies checked modular state, local edits, balanced composition,
rollback/undo inversion, tagged rebasing, revision replacement, pruning, repair
content, and forest deltas. `from_data` and `edit` require an `IdentityOrder`
built from explicit stable-ID/ordering-key pairs. Changesets retain that context;
composition and rebasing reject incompatible mappings. Temporal revision
metadata still has its separate role in rollback and inverse allocation.
Before using a newly allocated inverse or replacement revision, reconstruct
the checked change with `from_data(to_data(change), extended_order)`.

The test adapter checks the original V5 inputs against the full structural
inputs, which preserve identities lost by wire encoding. Its V5/V2 encoding is
limited to the original fixture forms and is not a production codec. Mutations
exercise operation operands, repair content, aliases, detached-only edits, and
revision ordering without reading `raw` or expected observations. Task 10a now
owns the production codec modules; task 10b still owns the pure kernel.

The expanded `field-compose-invert-rebase` case contains 24 ordered
observations. It covers pairwise composition, rollback and undo inversion,
rebasing with child callbacks, field deltas, and revision replacement. The
native adapter executes the supplied operation arguments and compares register
identities, callback traces, and allocator results. Its V2 decoding is test-only;
the task 10a production codecs are separate.

`src/watershed/tree/optional_field.gleam` implements the shared required/optional
field algebra. Child callbacks return candidate state through typed results.
Composition retains first-seen source-revision groups for unmatched moves.
Native algebra-law tests also check retained node references through the real
forest, including rollback, undo, and atomic refusals.
The schema/forest boundary rejects a required field left empty. Simultaneous
register mappings remain valid algebra even though the forest rejects direct
transfers around an occupied rename cycle.

Two narrower cases follow the five original container captures, so their
additional operations do not change the earlier captures' deterministic IDs:

- `container-foundations` covers envelope structure, ordered batch metadata,
  allocation data, attach/alias messages, contextual handles, and bootstrap-map
  bytes. It uses pinned upstream runtime consumers for encoding evidence.
- `summary-foundations` covers snapshot paths and bytes, nested Git entries,
  binary content, prior-summary tree/blob handles, and reference refusals. It
  invokes the pinned `SummaryTreeUploadManager`.

The two runtime cases now have native replay comparisons and the local-driver
interop gate above. `summary-tail`, native document publication, and real-service
mixed-client acceptance remain separate work.

The sequenced runtime uses canonical datastore/channel paths and rejects the
old direct envelope. Document-only handle resolution requires absolute paths;
`bind_handle(document, source_handle, value)` supplies the source context for
relative markers. Independent P2P helpers retain their single-segment contract.

### Hierarchical storage foundations

`fluid_summary` materializes snapshot trees and resolves summary handles against
an explicit prior summary. Blob content stays in `BitArray`; a summary handle
names a prior-summary path, not a Git object ID.

`git_storage.fetch_hierarchy` accepts a published commit ID and reads its tree
and blobs. A missing commit is an error. `stage_hierarchy` validates a resolved
tree, writes blobs and nested trees, and returns the staged root tree ID. It
does not publish a document summary or create a commit. Failed uploads may leave
unreferenced immutable objects on the server.

Run the controlled HTTP probe from the repository root:

```sh
node smoke/shared_tree_storage.mjs
```

The probe exercises the real JavaScript and BEAM storage APIs against a local
Historian-shaped server. It fetches, stages, and refetches the complete captured
`summary-tail` snapshot, comparing every path, kind, and blob byte, alongside
binary, escaped-name, empty-tree, and failure probes. It also runs as part of
`just test` and does not require a running Floodgate instance. Existing
`fetch_summary` and `upload_summary` callers still use the single-header format;
Task 13 replaces that path after the runtime and tree codecs can form a complete
document summary.

### Forest delta source contract

The `forest-delta` case runs the pinned `ObjectForest`, anchor visitor,
`DetachedFieldIndex`, and `applyDelta` implementation directly. Its 16
input-only scenarios cover optional primitive roots, fixed Root/Point and
KeyProbe objects, replacement and retained anchors, detached ranges, ordered
renames, refreshers, destruction metadata, copy behavior, and refused missing or
occupied sources.

Each action produces one checkpoint. Accepted checkpoints contain the visible
root, named reference status and value, detached atom/root/revision/value data,
and the next detached-root ID. Rejected final actions contain
`accepted: false` and `state: null`; raw evidence keeps the upstream error and
readable post-failure forest/index state. Revision identities are normalized
through the real ID compressor to stable UUIDs. Object fields use UTF-8 byte
ordering.

The copy action rebuilds a forest from its actual roots and clones the detached
index. The native runner performs typed export/import under a fresh view ID and
compares all checkpoints on Erlang and JavaScript. This is an in-memory copy
check, not a summary codec test. The case does not claim atomic upstream failure,
public detached editing, simultaneous cyclic rename support, or SharedTree
document interoperability.

### Native persistent forest

`src/watershed/tree/forest.gleam` stores attached and detached nodes in persistent
Gleam data structures. Give `new` and `import_data` a fresh `StableId` for each
independent view or fork. The forest performs no random generation or compressor
allocation. A `NodeRef` belongs to the accepted state sequence of that view;
replacement changes identity, detachment preserves it, and destruction or a
different view makes the reference invalid.

The root uses `Option(TreeValue)`, including absent optional roots and explicit
null leaves. `read` distinguishes absent optional fields from invalid paths.
`validate_subtree` checks retained content without imposing document root types.

Native tree modules construct checked `Delta` values. The forest applies
builds, detach passes, ordered root transfers, attach passes, and destruction to
candidate state, then checks schema and ownership. Errors return no candidate.
Global changes can update an old detached child without changing its replacement.
Refreshers reconstruct missing content only when needed. Self-renames are no-ops;
occupied cyclic transfers and duplicate attachments are errors. These internal
operations do not provide an application API for editing removed objects.

`export_data` and `import_data` preserve detached atom identities, root IDs,
latest-relevant revisions, and the allocation watermark. They do not persist
local `NodeRef` values or read/write Fluid summary bytes. History-driven
collection and wire codecs remain later tasks. The original
`detached-child-edit` case still requires those later runtime components.

### Native ID compression

`src/watershed/fluid_ids.gleam` implements the document compressor in pure Gleam.
It distinguishes session UUIDs, stable UUIDs, session-space integers, and op-space
integers with opaque types. Callers receive a candidate state on success and a
typed error on invalid ranges, unknown IDs, UUID collisions, or corrupt persistence
data. No compressor operation mutates the input state.

The `id-ranges` adapter executes only `input` through that native API. Its
comparisons include creation ranges and exact serialized base64 strings, plus
numeric and UUID observations. The upstream producer supplies explicit restore
bytes and session IDs in the input. The added traces cover interleaved cluster
splits, extension of the last document cluster, eager IDs, pending IDs across
restoration, UUID carry across version/variant positions, and offsets above
`2^52`. Generator checks reject missing trace steps or restoration inputs.

The selected serialization format is version 2: little-endian float64 integer
fields and a 122-bit UUID payload without its fixed version/variant bits.
The native implementation uses four bounded integer limbs for that payload.
It rejects unsafe wire integers and UUID-space exhaustion on both targets.
Local generation stops before its next-range cursor would exceed the safe
integer domain.

`serialize(state, true)` includes local pending state; `serialize(state, false)`
writes sequenced state for a summary. `deserialize` requires the saved session
when restoring local state and a new session when loading a summary. Range
reservation size is transient and resets to 512 after restoration, matching
upstream. The document runtime will adopt this module in Task 11; Task 4 does
not yet enable native SharedTree editing.

### Native fixed-schema validation

`src/watershed/tree/schema.gleam` validates schema-v2 definitions and tree values
in pure Gleam. Stored schemas and desired view schemas have separate opaque
types. Both use the persisted schema format; the view API does not accept
JavaScript `TreeViewConfiguration` objects.

The supported definitions are objects, required (`Value`) and optional fields,
and the canonical string, finite-number, boolean, and null leaves. Array,
map, handle, identifier-field, and unknown semantic kinds return typed errors.
Malformed JSON or schema shapes, unsupported versions, incompatible schemas,
and invalid values have distinct error variants and location details.

Use `stored_from_string` and `view_from_string` for schema blobs. These entry
points check the original JSON for duplicate declarations, including names
written with different escape sequences. The `*_from_json` convenience APIs
cannot recover duplicate names a caller's JSON parser has discarded.

`can_view` checks the ordinary fixed view without upgrades or permissive
unknown-field options. It compares field cardinality and allowed-type sets
without relying on JSON member order. Unused extra definitions and persisted
metadata do not prevent viewing; differences in shared definitions still can.
The opaque schema retains the persisted data for later codec work.

`validate_root`, `validate_root_field`, `validate_field`, and `validate_subtree` check nested values
without allocating IDs or changing state. Pass `None` to validate absence and
`Some(NullValue)` for a present null leaf. Required clears, duplicate or unknown
object fields, wrong node types, and non-finite numbers fail. Finite doubles
are not limited to the compressor's safe-integer range. Validation accepts
negative zero; the later insertion layer must normalize it to positive zero
as upstream does.

The `schema-validation` fixture contains 31 checks from upstream schema
extraction, compatibility comparison, and field validation. Its native runner
receives only `input` and compares the complete ordered acceptance results.
Native tests check error variants and paths, corrupt data, duplicate names,
and JavaScript NaN/infinities outside the JSON fixture. The original
`schema-profile` summary remains unchanged and awaits the later forest/codec
tasks. Task 5 does not enable tree edits or summary loading.

### Compatibility inventory and implementation owners

The generated manifest records observed field kinds, codec versions, tree-index
metadata, document schema, and service summary paths. Index metadata versions
are distinct from the codecs of the blobs they describe: notably the forest's
index metadata is version 3 while its content codec is version 2.

| Surface | Evidence | Native plan tasks |
| --- | --- | --- |
| Session/op IDs, eager IDs, interleaved allocation, restoration, precision boundaries | `id-ranges`; allocation messages and compressor blobs throughout | 4, 11 |
| Fixed schema, required null, optional absence, Unicode keys and finite numbers | `schema-validation` (native), `schema-profile`, `null-and-absence`, `unicode-and-numbers`, `invalid-profile` | 5, 10 |
| Forest, detached roots, repair content, parent/child replacement | `forest-delta` (native), `parent-child-both-orders`, `detached-child-edit`, forest and detached-index summaries | 6, 13 |
| Value/Optional v2, register moves, simultaneous register swaps | `field-compose-invert-rebase`, `optional-set-clear`, conflicting writes | 7, 10 |
| Modular v5, generic nested fields, aliases, replacement revisions, builds/refreshers/pruning | `modular-nested-algebra` (native), `nested-independent` | 8, 10 |
| SharedTreeChange v5, Message/EditManager v7; pending revisions, stale peers and min-sequence | `history-reconciliation` (native); `multiple-pending`, `history-window`, both-order cases | 9, 10 |
| Real root map, `"tree"` handle, SharedMap op/header, hierarchical addresses | `bootstrap-map-handles` | 11, 12, 14 |
| Grouped runtime messages, inner positions, ID allocation, runtime document schema | `batched-commits`, full container history | 11, 12 |
| Accepted-before-ack and never-submitted reconnect states | `history-reconciliation` (native); `reconnect-before-ack` | 9, 11, 14 |
| Snapshot at S, data edit before publication at P, complete interval and later tail | `summary-tail` | 13 |
| Aliases, recent batches, datastore/channel metadata, protocol quorum and attributes, GC metadata v3 | Full container snapshots plus `profile.json` paths | 11, 13 |
| Upstream-written summary reload and further editing; native cells explicitly absent | `summary-writer-matrix` | 13, 15 |
| Strict corpus comparison and both-target reader | Manifest, generator guard tests, Gleam fixture tests | 16 |
| Stock-driver create/edit/summary/reload and both native Phoenix joins | Pinned real-service preflight | 12, 14, 15 |

`ModularEditBuilder.Generic` is reachable through nested edits even with arrays
excluded. Detached-register movement is also required independently of a public
move API. The dependency graph includes Sequence v3, Forbidden v1, and Identifier
v1; presence in that graph does not authorize user-facing arrays, maps, or
experimental shared branches. The fixed profile excludes those schemas, wire
compression/chunking, sweep, and schema evolution.

Two upstream behaviors matter for native error handling. Public edits through a
removed-node reference are refused; a peer edit authored while the node was
still attached can nevertheless update retained detached content and survive
reload. Invalid wire messages invalidate the public view. The oracle separately
observes internal forest, schema, history, and compressor state to distinguish
that fail-stop behavior from partially applying a malformed change.

The field algebra also maps child changes through a simultaneous register swap.
Directly applying the corresponding occupied two-way detached rename cycle to
the pinned forest visitor is refused (`0x7cf`). Both outcomes are recorded; the
oracle does not replace that refusal with a test-written scratch-register
algorithm.
# Typed schema authoring capture

The main corpus generator owns `profile.json`, `manifest.json`, and `cases/`.
Compression, schema-authoring, and typed API captures are independent fixtures:
main-corpus generation preserves them; `pnpm check` compares only files that
generator owns. Use their dedicated capture and comparison commands when
changing those contracts.

An isolated schema-authoring source batch writes `schema-authoring.json`, so
registering its tests cannot change the main corpus's deterministic identities.
Its 13 independent `SchemaFactory` declarations cover leaves, optional roots,
named collections, records, shared children, nesting, and cross-factory composition.
The native schema-builder tests check the reference pins, exact case set,
two-way compatibility, and normalized persisted schemas.

```sh
npm --prefix tools/shared-tree-oracle run source:verify
node --input-type=module -e 'import { runSource } from "./tools/shared-tree-oracle/source.mjs"; await runSource("tools/shared-tree-oracle/.output/schema-authoring", { corpus: true });'
cp tools/shared-tree-oracle/.output/schema-authoring/schema-authoring.json test/fixtures/shared_tree/schema-authoring.json
gleam test --target erlang -- --filter shared_tree_schema_builder
gleam test --target javascript -- --filter shared_tree_schema_builder
```

Repeat the capture and compare it with the committed fixture:

```sh
cmp test/fixtures/shared_tree/schema-authoring.json tools/shared-tree-oracle/.output/schema-authoring/schema-authoring.json
```

Use `runSource` with `corpus: true`; the smoke publication command does not
publish this file. If prerequisites are missing, restore the pinned packages
and use `source:prepare` before capturing.

## Typed API contract capture

The isolated final corpus batch writes `typed-api-authoring.json` and
`typed-api-live.json`. The former records persisted union/recursive/Identifier
schemas, actual union variants and finite recursive values, and compressor
allocations for nested initialization, transactions, and reconciliation.
The latter retains actual Fluid node objects across moves, replacements,
undo, transactions, reconciliation, reconnect, forks, and schema invalidation.
Its identity observations use object equality, not labels or Identifier values.
Removed-node access differences are named explicitly.

Run from the repository root:

```sh
npm --prefix tools/shared-tree-oracle run source:verify
node --test tools/shared-tree-oracle/source.test.mjs
node --input-type=module -e 'import { runSource } from "./tools/shared-tree-oracle/source.mjs"; await runSource("tools/shared-tree-oracle/.output/typed-api", { corpus: true });'
cp tools/shared-tree-oracle/.output/typed-api/typed-api-authoring.json test/fixtures/shared_tree/typed-api-authoring.json
cp tools/shared-tree-oracle/.output/typed-api/typed-api-live.json test/fixtures/shared_tree/typed-api-live.json
```

Repeat the capture, then compare both files:

```sh
cmp test/fixtures/shared_tree/typed-api-authoring.json tools/shared-tree-oracle/.output/typed-api/typed-api-authoring.json
cmp test/fixtures/shared_tree/typed-api-live.json tools/shared-tree-oracle/.output/typed-api/typed-api-live.json
```

These captures require `corpus: true`. Default smoke publication remains
unchanged. Scenario inputs describe operations independently of their captured
observations; native runners must execute the inputs rather than infer actions
from expected results.
