# SharedTree runtime (experimental)

Watershed supports fixed objects, dynamic maps, named recursive arrays,
Identifier fields, and explicit schema evolution for the object/map subset on
JavaScript and BEAM.
Interoperability coverage
uses Fluid Framework **3.1.0** and the pinned Floodgate service. The gate
compares upstream, JavaScript, and BEAM authors, reconnects pending edits, and
loads and continues editing across object, map, and schema-evolution summary
matrices. This claim applies to the declared profile, not arbitrary Fluid
documents, services, or package versions.

The [client compatibility matrix](shared-tree-client-compatibility.md)
compares the full pinned SharedTree API surface with both native targets,
separating collaboration blockers, local API differences, and missing proof.

Inbound change detection compares only tree channels addressed by the completed
operation batch. Operations on a map or counter do not materialize unrelated
trees. Tree channels still advance their sequence positions, and array
mutations still emit change events when their final values compare equal.

This guide follows a tree through its life. You declare a schema and open a
typed tree, create the container that holds it, and edit it alone or in
transactions. Then you undo, branch, and merge; survive reconnects and crashes;
and grow the document with new datastores and aliases. The guide ends with what
the profile leaves out and the checks that prove what it covers.

## The supported profile

The schema subset includes nested objects, required and optional fields,
dynamic maps, and string, finite number, boolean, and null leaves. The M2
profile uses `MapRoot`, `DynamicMap`, and `MapPoint`. Map values can contain
leaves, fixed objects, and nested `DynamicMap` nodes. Map keys are arbitrary
strings, including empty, Unicode, numeric-looking, and prototype-like keys.
Key and entry reads use canonical UTF-8 key order.

The [profile manifest](../test/fixtures/shared_tree/profile.json) records upstream
commit `c3c5bf0ecd313362e83fe8a02b7d39e7e0736960` and Floodgate commit
`0eb493fc46d1bb9baf1151a6ccdde93544e057e7`. Its `oldestSupportedClient: 2.117.0`
field is container metadata, not a claim of tested Fluid 2.x compatibility.
The default layout uses alias `root` -> datastore `A`, a bootstrap map at `/A/root`
with a `"tree"` handle, and a tree at `/A/_C`.

Ordinary connections can load published upstream SharedTree summaries for this
fixed container and schema profile without a caller-supplied seed. The checked
`runtime_core.BootstrapSeed` and `connect_via_seed` remain available for injected
transports. Both targets can also create new containers for this profile with
`create_tree_container`. Use `create_tree_container_with_layout` for declared
additional datastores and channels. Arbitrary Fluid factories remain unsupported.

On either facade, `resolve_root(document)` returns the checked bootstrap
`SharedMap` or an error before readiness. Its handle preserves the full route,
such as `/A/root`. Existing `root(document)` still names the native
`/watershed/root`; use `resolve_root` for routed seeds. Document-only handle
resolution requires an absolute marker. Use
`bind_handle(document, source_handle, value)` to resolve a relative marker in
its source channel's datastore.

After readiness, call `open_tree(document, declaration)` to check the bootstrap
map's `"tree"` binding and open a `watershed/tree.Tree(a)`. The API compiles the
declaration's schema and snapshot codecs. Use
`resolve_tree(document, marker, declaration)` for an explicit custom route.

Identifier fields use `Generate` for new content and `Assigned(string)` for an
existing or external ID. The document compressor materializes generated IDs;
reads return `Assigned(string)`. An attached
Identifier field is read-only, so changing an ID requires replacing its parent
object. Duplicate custom strings are allowed and do not make two nodes the same
node: moves, references, and `node_in_document` constraints still use node
identity.

Messages can compress known IDs with the author's session and allocation
range. Summaries resolve finalized IDs from their stored compressor state and
have no author session. Loading, reading, moving, and validating nodes never
generate replacement IDs.

The Identifier profile does not add incremental FieldBatch chunks, arbitrary
container layouts, `Tree.shortId`, an identifier index, global uniqueness
checks, a detached JavaScript-style node builder, or UUIDv5 healing.
Transactions are synchronous and limited to one tree. Undo and redo use
application-owned, runtime-local revertible handles. The optional
`watershed/tree/history_stack` helper supplies pure stack policy, not persistent
history or automatic ownership.

## Typed SharedTree application API

Declare ordinary Gleam records with `watershed/tree/schema_builder` and pass
the `Root(a)` declaration to creation or opening. These APIs compile it for
you and return `InvalidSchema` for invalid declarations. Within a connected document,
`create_tree` and `open_tree` return the same `watershed/tree.Tree(a)` used for
edits, observation, transactions, branches, and undo. There is no separate
live-view binding.

This declaration includes a generated Identifier, an optional string, and an
optional null. Getters and constructor arguments must describe the same record:

```gleam
import gleam/javascript/promise.{type Promise}
import gleam/option.{type Option, None}
import gleam/result
import watershed
import watershed/container
import watershed/tree
import watershed/tree/error
import watershed/tree/schema_builder as builder

pub type Card {
  Card(
    id: builder.Identifier,
    title: String,
    note: Option(String),
    status: Nil,
    deleted_at: Option(Nil),
  )
}

pub fn title() -> builder.Property(Card, String) {
  builder.required(
    key: "title",
    node: builder.string(),
    get: fn(card: Card) { card.title },
  )
}

pub fn configuration() -> builder.Root(Card) {
  builder.object5(
    builder.factory(scope: "example"),
    "Card",
    Card,
    builder.identifier(key: "id", get: fn(card: Card) { card.id }),
    title(),
    builder.optional(
      key: "note",
      node: builder.string(),
      get: fn(card: Card) { card.note },
    ),
    builder.required(
      key: "status",
      node: builder.null(),
      get: fn(card: Card) { card.status },
    ),
    builder.optional(
      key: "deletedAt",
      node: builder.null(),
      get: fn(card: Card) { card.deleted_at },
    ),
  )
  |> builder.root
}

pub fn create(
  config: container.CreateConfig,
  declaration: builder.Root(Card),
) -> Promise(Result(String, error.Error)) {
  watershed.create_tree_container(
    config,
    declaration,
    Card(builder.Generate, "Draft", None, Nil, None),
  )
}

pub fn open(
  document: watershed.Document(root),
  declaration: builder.Root(Card),
) -> Result(tree.Tree(Card), error.Error) {
  watershed.open_tree(document, declaration)
}

pub fn rename(
  handle: tree.Tree(Card),
  value: String,
) -> Result(Card, error.Error) {
  use root <- result.try(tree.required_root(handle))
  use _ <- result.try(tree.set(root, title(), value))
  tree.read_root(handle)
}

pub fn read_and_watch(
  handle: tree.Tree(Card),
  changed: fn(Result(Card, error.Error)) -> Nil,
) -> Result(#(Card, tree.Subscription), error.Error) {
  use initial <- result.try(tree.read_root(handle))
  use subscription <- result.try(tree.observe(handle, changed))
  Ok(#(initial, subscription))
}

pub fn release(
  handle: tree.Tree(Card),
  subscription: tree.Subscription,
) -> Result(Nil, error.Error) {
  tree.unsubscribe(subscription)
  tree.dispose(handle)
}
```

Creation returns a document ID; it does not connect or automatically retry a
lost response. After connecting and reaching readiness, pass the same root
declaration to `open_tree`. It checks the bootstrap map's `"tree"` binding
instead of assuming a fixed channel address. The BEAM facade has the same
declaration inputs and returns the same `Tree(a)`; its container creation result
is synchronous rather than a promise.

`read_root` and `read` return immutable snapshots. Changing a local record or
list submits nothing. `Ref(a)` captures an object, array, or map identity in
one tree checkout. It follows a surviving node through moves, but never
retargets a replacement with the same application ID. Leaves remain values.
For a selected array item, use `array_remove_node` or `array_move_before`;
index operations instead use the sequence as it exists when the call runs.
Refs are not data to insert and are not an application equality key.

Use `map_get`, `map_set`, `map_delete`, and `read` on a `Ref(Dict(String, a))`.
Per-key edits, recursive map values, reconnect, and full-summary reload remain
part of the M2 profile.

Required roots take their value directly. `optional_root(node)` returns
`Root(Option(a))`, so creation takes `None` or `Some(value)`, not another
outer option. Optional properties distinguish absence from a present null:
`None` differs from `Some(Nil)`. Identifier reads return `Assigned(string)`.
Creation and `*_new` edits permit `Generate`; ordinary snapshot writes reject
it. Identifier properties are read-only, and their strings are not node
identity.

Properties from another record are type errors. A descriptor for the same
record but an undeclared key or different field definition is checked at
runtime. `object0` through `object8` cover small records; compositional
`object` declarations have no fixed property limit. See the
[authoring guide](shared-tree-schema-authoring.md) for collections, unions,
recursion, and the typed object reader.

Observation is changes-only. Registration delivers no initial snapshot, and
a commit elsewhere in the same tree and checkout can repeat an equal value.
`subscribe_changes` reports schema and content events; `subscribe_commits`
reports commit metadata and history hooks. Callbacks can read committed state
and unsubscribe, but reentrant edits return `ReentrantEdit`.

For a custom route, use `resolve_tree(document, marker, declaration)`. To inspect
an incompatible schema, use `inspect_tree`, then `tree.compatibility`.
`can_view`, `can_upgrade`, and `is_equivalent` answer different questions.
Request `tree.upgrade_schema` explicitly; opening never initializes content or
upgrades a schema. Reads and edits recheck compatibility, including after a
remote upgrade. Equivalent upgrades allocate nothing and emit no event.
An upgrade can lose to concurrent data edits and settle as an empty change;
there is no automatic merge or retry of losing schemas.

Errors from factories and tree operations use `watershed/tree/error.Error`.
Invalid values retain the original `TreeError`; creation failures retain the
complete `container.CreateError`. Use `error.to_string` at presentation
boundaries, not to recover categories from text.

Unsupported versions, incompatible schemas, and corrupt input return explicit
errors. Failed bootstrap does not expose a writable partial document. Invalid
local edits leave the tree, pending edits, allocations, events, and outgoing
messages unchanged.

`unsubscribe` and `dispose` are idempotent. Disposing a document-tree handle
releases its subscriptions and anchors without closing the document or other
handles. Disposing a fork also releases its checkout and retained history.
Closing the document invalidates every handle; after reload, open the tree and
capture fresh references.

## Create a SharedTree container

Use [typed schema authoring](shared-tree-schema-authoring.md) to derive
stored/view schemas and checked Gleam snapshot codecs from one declaration.
The schema builder supports named collections, compositional objects of any
arity, and required/optional roots on JavaScript and BEAM.

`watershed.create_tree_container` returns a
`Promise(Result(String, error.Error))`;
`watershed_beam.create_tree_container` returns
`Result(String, error.Error)`, with errors from `watershed/tree/error`. Pass a
`container.CreateConfig(base_url, tenant, token)`, a `builder.Root(a)`,
and an initial value of type `a`. Required roots take their value directly;
optional roots already use `Option(value)`. The API compiles the declaration and encodes
construction data; callers do not pass `TreeValue` through the application
facade.

Creation sends one authenticated POST to the pinned Floodgate service and
returns its assigned document ID. It does not start a WebSocket connection or
document runtime. Obtain
a document-scoped token for that ID, call the existing `connect`, then follow
`open_tree(document, declaration)`. Keep the returned ID if token
acquisition or opening fails; retry opening that document, not creation.
If the creation response is lost or invalid, the service may have created a
document. Watershed reports that uncertainty and does not retry the POST.

The initial layout uses alias `root` -> datastore `A`, a bootstrap map at
`/A/root`, and a tree at `/A/_C`. The logical code package is
`watershed-shared-tree`; an upstream reader must provide a matching application
loader and view schema. The library has no Fluid SDK runtime dependency.
Use `create_tree_container_with_layout` to include declared stores and channels
in that first POST. The open-document APIs above add runtime-owned detached
datastores and channels after connecting.

The [standalone CLI example](../examples/shared_tree_cli) creates a document on
JavaScript, edits it on BEAM, and reopens it without an SDK seed. Local token
minting in that example is for development; applications supply service-issued
tokens. Run `just shared-tree-create-test` for the native and HTTP checks, or
`just shared-tree-create-interop` for the pinned-service creation matrix.

The [browser checklist example](../examples/shared_tree_checklist_lustre) creates
the same fixed-layout container from a Lustre application, then edits an
object-and-array schema in two browser contexts. It mints development tokens
in the browser for the local Floodgate stack; production applications must
obtain tenant-write and document tokens from a backend. The application owns
native revertible handles for local undo and redo, groups **Complete all** in
one transaction and undo step, clears invalidated history, and releases its
subscriptions and handles on close. Reload restores committed data but not the
page-local history stacks.

The [live project brief](../examples/shared_tree_project_brief_lustre) adds a
nested owner and schedule, an optional review, and milestone rows keyed by
immutable IDs. Native inputs publish individual property assignments while
Ripple presence shows advisory field selections without editing the tree.
It uses the same local development service and authentication limitations.

## Declare an initial container layout

Start with `container.layout()` and declare additions to the standard bootstrap.
Store declarations create a SharedMap entry point named `root`. Map bindings
can point forward or form cycles; creation checks the complete graph before
sending the POST.

```gleam
import gleam/json
import gleam/option.{Some}
import watershed/container

pub fn initial_layout() -> container.Layout {
  container.layout()
  |> container.with_data_store("catalog", Some("public"))
  |> container.with_map("catalog", "settings", [
    #("theme", json.string("dark")),
  ])
  |> container.with_binding("A", "root", "catalog", "catalog", "root")
  |> container.with_binding("catalog", "root", "settings", "catalog", "settings")
}
```

Both facades expose
`with_initial_tree(layout, store, channel, declaration, initial)`.
It returns `Result(container.Layout, error.Error)` and supports a different
schema for each additional tree, including channels in datastore `A`.
Pass the completed layout as the last argument to
`create_tree_container_with_layout(config, declaration, initial, layout)`.
Its return type and creation uncertainty match `create_tree_container`.
All initial trees share one document ID compressor.

Names must be canonical, unescaped path components without a leading dot.
Store IDs, aliases, channel IDs within a store, and map keys must be unique.
An alias cannot shadow a store ID. Creation rejects undeclared handle targets,
non-map binding sources, and bindings that replace an existing map key,
including the primary `"tree"` binding. The standard `A/root`, `A/_C`, and
`root` alias remain reserved. Initial aliases publish their stores as summary
roots; unaliased stores can be reached through declared bindings.

This API uses the registered bootstrap and map-root graph factories with code
package `watershed-shared-tree`. Supply both factories to an upstream loader.
It does not install executable factories or enable blob or cross-container
handles. `just shared-tree-layout-interop` checks both creators, three fresh
readers before and after a native summary, cyclic bindings, alias lookup, and
continued secondary-tree array moves without changing the primary tree.

## SharedTree transactions

Transactions are synchronous and stay within one tree checkout. The callback
uses the same handle and normal edit functions; its `Result` chooses commit
or abort:

```gleam
import gleam/result
import watershed/tree
import watershed/tree/error
import watershed/tree/schema_builder as builder

pub type DraftAbort {
  EditFailed(error.Error)
  InvalidTitle
}

pub fn commit_title(
  handle: tree.Tree(record),
  title: builder.Property(record, String),
) -> Result(Nil, tree.TransactionError(error.Error)) {
  tree.transaction(handle, [], fn(handle) {
    use root <- result.try(tree.required_root(handle))
    tree.set(root, title, "committed")
  })
}

pub fn abort_draft(
  handle: tree.Tree(record),
  title: builder.Property(record, String),
) -> Result(Nil, tree.TransactionError(DraftAbort)) {
  tree.transaction(handle, [], fn(handle) {
    use root <- result.try(
      tree.required_root(handle) |> result.map_error(EditFailed),
    )
    use _ <- result.try(
      tree.set(root, title, "temporary") |> result.map_error(EditFailed),
    )
    Error(InvalidTitle)
  })
}

pub fn update_while_item_exists(
  handle: tree.Tree(record),
  selected: tree.Ref(item),
  title: builder.Property(record, String),
) -> Result(Nil, tree.TransactionError(error.Error)) {
  tree.transaction(handle, [tree.node_in_document(selected)], fn(handle) {
    use root <- result.try(tree.required_root(handle))
    tree.set(root, title, "item still exists")
  })
}
```

When rollback succeeds, `Aborted` carries the callback's application error.
If rollback itself fails, `TransactionFailed` carries the rollback error instead:
the runtime could not confirm an abort. Setup, runtime, constraint, transport,
and callback-exception failures also return `TransactionFailed`. An exception
also triggers rollback.

Nested transactions use savepoints. An outer success with visible edits
produces one composed commit; intermediate edits, inner scopes, aborts, and
no-ops produce no public content event. An outer abort submits nothing.
Rollback restores content but can preserve compressor advancement; preview
node identities are not recycled.

`node_in_document(selected)` captures identity, not a path. A move preserves
the constraint; a missing or foreign node fails before the callback runs.
Sequencing checks it again, so a removal that wins first suppresses the
constrained edits. Async or cross-tree transactions, schema upgrades inside
transactions, `noChange`, metadata, and post-processors are unsupported.

## SharedTree undo and redo

An eligible local content commit offers a one-shot revertible factory. Acquire
it during the commit callback; after delivery it expires, and acquisition is
shared across subscribers. Remote and schema commits supply no local undo
entry. Settlement reports the sequenced outcome, not a successful local edit
or merge.

```gleam
import gleam/option.{type Option, None, Some}
import gleam/result
import watershed/tree
import watershed/tree/error
import watershed/tree/history_stack as history

pub type HistoryMessage {
  Captured(tree.CommitKind, Bool, Option(tree.Revertible))
  Settled(tree.CommitOutcome)
  Disposed(tree.Revertible)
}

pub fn watch_history(
  handle: tree.Tree(a),
  enqueue: fn(HistoryMessage) -> Nil,
  report: fn(error.Error) -> Nil,
) -> Result(tree.Subscription, error.Error) {
  tree.subscribe_commits(handle, fn(event) {
    let tree.CommitEvent(kind, local, factory, settlement) = event
    case factory {
      None -> enqueue(Captured(kind, local, None))
      Some(acquire) ->
        case acquire(fn(entry) { enqueue(Disposed(entry)) }) {
          Ok(entry) -> enqueue(Captured(kind, local, Some(entry)))
          Error(error) -> report(error)
        }
    }
    case settlement {
      None -> Nil
      Some(register) ->
        case register(fn(outcome) { enqueue(Settled(outcome)) }) {
          Ok(Nil) -> Nil
          Error(error) -> report(error)
        }
    }
  })
}

pub fn undo(
  stack: history.History(tree.Revertible),
) -> Result(history.History(tree.Revertible), error.Error) {
  case history.next_undo(stack) {
    None -> Ok(stack)
    Some(entry) -> {
      use _ <- result.try(tree.revert(entry, tree.DisposeRevertible))
      Ok(history.consume_undo(stack))
    }
  }
}
```

`enqueue` must defer application updates: commit callbacks must not reenter
an update loop during a revert. The Lustre bindings do this with microtasks.
Route each captured commit with `history.route(stack, kind, local, entry)`.
It returns the next stack and entries to dispose when a new default commit
clears redo, including schema commits with no revertible. Remote commits leave
both stacks unchanged. Edits that produce no commit need no routing.
Undo commits route to redo; redo commits route to undo.
For redo, use `next_redo` and `consume_redo`. Consume an entry only after
reversion succeeds. `prune` removes disposed entries; `clear` returns all
remaining entries for cleanup. The helper is pure: it subscribes to nothing,
owns no document, and does not acquire or dispose handles for you.

Revertibles belong to the application, not the document-tree handle that
observed them. Use `DisposeRevertible` to consume one on success or
`KeepRevertible` to retain it for repeated reversion. Release unused entries
with `dispose_revertible`; repeated disposal is safe. Disposal callbacks run
after disposal is installed. `revertible_status` is checked, while
`revertible_revision` remains available after disposal or document close.

Reconnect preserves handles in the same runtime. Closing it, disposing a
fork, or merging that fork with `DisposeSource` releases the corresponding
history. Summary reload restores committed document state, not application
stacks or old handles. Schema undo, remote-commit undo, persisted stacks,
cross-tree atomic undo, `clone-to-view`, and `revertTo` are unsupported.

## SharedTree local branches

`tree.fork` returns another `Tree(a)` in the same runtime, document, and tree.
It supports the same reads, identity edits, transactions, observation, and
history. Its edits remain local until merged:

```gleam
import gleam/result
import watershed/tree
import watershed/tree/error
import watershed/tree/schema_builder as builder

pub fn start_review(main: tree.Tree(a)) -> Result(tree.Tree(a), error.Error) {
  tree.fork(main)
}

pub fn publish_review(
  main: tree.Tree(record),
  draft: tree.Tree(record),
  title: builder.Property(record, String),
) -> Result(Nil, error.Error) {
  use root <- result.try(tree.required_root(draft))
  use _ <- result.try(tree.set(root, title, "reviewed draft"))
  use _ <- result.try(tree.rebase_onto(draft, main))
  tree.merge(main, draft, tree.DisposeSource)
}
```

The caller retains the draft on failure and can inspect, retry, or dispose it.
`DisposeSource` releases it after a successful merge; `KeepSource` retains it
for more edits and later merges. `branch_status` returns a checked
`DocumentBranch`, `BranchValid`, or `BranchDisposed`.

Subscribe on the branch to acquire its history. A branch commit does not
settle just because the local forest changed: it must reach sequencing through
a merge. Accepted settlement registrations are independent of the original
subscription, but source disposal cancels that source's outstanding
registrations.

Checkouts pin ancestry and repair data in memory; descendants retain their
own pins. Reconnect in the same runtime preserves them, while close or a fresh
summary load loses local checkouts and handles. Only merged state reloads.
Branch schema authoring, shared or persisted branches, cross-runtime or
cross-tree merge, historical checkouts, portable branch handles, offline
authoring, automatic journaling, managed undo stacks, and preview diffs are
outside the profile. Unsupported reconciliation fails atomically.

## Summaries and reconnect

Manual `summarize` publishes a complete tree document when synchronized with
its original routing and protocol metadata. Automatic summary policy still
skips tree documents. New edits require readiness; disconnected,
bootstrapping, and catching-up clients reject them without changing visible
state. Accepted edits remain visible across a transport loss.

Reconnect keeps the core and compressor, replays the sequenced tail, waits for
the old submitting session's leave and the new join, and resubmits only edits
the server has not accepted. Missing history or failed repair retains pending
state with an explicit error. Earlier unacknowledged ID ranges stay ahead of
new rollback ranges and the edits that use them. Authorization refusal stops
reconnect with the pending tree readable; recoverable connection failures use
a bounded, delayed retry and report through `connection_observation`.

This path keeps state in memory. Explicit checkpoints support restart
recovery below, not offline authoring. The service gate includes the six
focused reconnect schedules on each native target, three-client editing, and
fresh summary readers. SharedTree has no P2P mode; a compatible service
transport alone does not establish operation or persistence compatibility.

## Recover pending tree edits

Both native facades expose `pending_checkpoint(document)`. It flushes queued
submissions and returns a versioned JSON checkpoint for a persisted SharedTree
document, including pending array moves and subsequent edits. The checkpoint
retains the original compressor session, native node identities, authoring
history, submission identities, and the sequenced document base. It contains no
connection token.

Your application owns storage. Serialize the returned JSON and durably replace
the previous checkpoint in your chosen store. Local edits that the server has
not accepted must appear in the last successfully stored checkpoint to survive
a crash. Recovery also replays later server-accepted edits. This API does not
journal each edit automatically. Stop the old runtime before restoring, and
never run two copies of the same checkpoint concurrently.

Pass the parsed checkpoint to `connect_resuming` with fresh connection
credentials. The JavaScript facade takes the usual `WatershedConfig`, the
`checkpoint:` argument, and `on_ready:`; it returns
`Result(Document(root), String)`. The BEAM facade takes the usual labeled
connection arguments plus `checkpoint:` and waits before returning that same
result shape. Invalid, unsupported, or wrong-document checkpoints fail before
a transport opens. Recovery replays missing operations, waits for the old
session's leave and the new join, and resubmits only work not already accepted
by the server. A move accepted before the crash is acknowledged, not repeated.

A stored checkpoint can span a later reconnect of the original runtime.
Recovery recognizes accepted resubmissions by their logical batch identity and
complete contents, including peer rebases at the submission's authoring
sequence. It removes accepted prefixes and resubmits only the saved suffix.
After replay acknowledges all saved work, the runtime switches to a fresh
allocation session that includes later server-accepted IDs.

Reacquire typed tree and node handles after restart. Subscriptions, revertible
handles, and application undo stacks are not restored. Capture rejects active
transactions, unmerged local branches, detached graphs, pending attachments or
aliases, pending ordinary DDS edits, and incomplete replay rather than losing
that state. Settle or dispose those before capturing. The checkpoint is a
local recovery format, not a Fluid summary or a portable branch format.

At the detached-root ID limit, checkpoints use `nextRoot: -1` to record
exhaustion. Readers without this sentinel support reject those checkpoints,
so keep a compatible reader when upgrading or rolling back.

`just shared-tree-recovery-interop` exercises disk capture, process kill, and
fresh-process restoration through pinned Floodgate for all JavaScript/BEAM
writer-reader pairs. Its 32 cells cover unsent moves, accepted-before-crash
moves, accepted edits newer than the checkpoint, and full or partial acceptance
after an intervening reconnect. Peer edits before resubmission and between
authoring and acceptance exercise historical rebase context. Each restored
writer continues editing and drains its pending queue. The eight delayed
cases also store another pending checkpoint and recover from a second crash.

## Build a graph in an open document

A ready, writable service document can grow beyond its bootstrap layout.
`create_data_store(document)` creates a detached datastore, and
`data_store_root(store)` returns its entry-point map. Use
`create_map_in(document, store)` and
`create_tree_in(document, store, declaration, initial)` to add
detached channels there. `create_tree` adds a detached tree to the bootstrap
datastore. The JavaScript and BEAM facades expose the same calls with matching
`Result` return types. Both also expose
`resolve_tree(document, marker, declaration)` and
`open_tree(document, declaration)`. Use `tree.handle_of(tree)` for its route and
`tree.revertible_revision(revertible)` for a retained revision.

Detached creation is local. It sends no transport message, but tree
initialization still emits the ordinary local commit, schema, tree, and
settlement events. You can edit the new channels, subscribe to them, and use
revertibles before publication.

Publication is implicit. Store a handle to any detached channel in an attached
map, and Watershed attaches that channel and every detached datastore or
channel reachable from it before the referencing map operation. A handle keeps
its source route, so relative handles resolve in the source channel's datastore
rather than the map that happens to carry them.

The runtime validates the complete attachment graph before it commits local
state or submits any message. Completed single-tree transactions can publish a
new graph; an active transaction on the target tree is refused. Local branches
do not publish bindings until merge, and dropping a branch leaves its detached
targets local. Undo can restore an earlier handle while preserving independent
edits to the target. `tree.revertible_revision(handle)` continues to report the
immutable revision captured by a revertible, including after disposal or
document close.

Published summaries retain routes to referenced channels and datastores.
Removing a reference updates GC routes without discarding the retained repair
data needed by undo; a fresh reader can load the published graph and continue
editing it. Reconnect resubmits the existing allocation, attach, and reference
history rather than assigning replacement identities.

Datastores belong to the runtime that created them. The APIs reject a datastore
from another document, a closed document, an incompatible tree view, or an
invalid schema or root without installing a partial graph or advancing
submission and compressor state. Creation is unavailable while the document is
disconnected, reconnecting, read-only, or still replaying history.

This is the supported native SharedTree profile, not arbitrary Fluid dynamic
object authoring. It does not add custom datastore factories, caller-selected
channel IDs, detached graph persistence across runtime close, offline
publication, blob or cross-container handles, GC sweep,
production token handling, cross-runtime handles, or broader DDS and schema
support.

## Publish a datastore alias

`try_set_alias(store, "public")` publishes the datastore's complete attachment
graph and requests a container-wide name. It takes the runtime-owned `DataStore`,
not a document and a separate datastore ID. JavaScript returns
`Promise(Result(container.AliasResult, String))`; BEAM waits and returns
`Result(container.AliasResult, String)`.

The result is `AliasSuccess`, `AliasConflict`, or `AlreadyAliased`. The first
sequenced claim wins; an alias cannot hide an existing datastore identity.
Conflicts leave the document usable and the newly published graph attached,
so the caller can retry another name. Concurrent calls for the same datastore
and name share one submission and receive its exact outcome. After this
runtime has successfully claimed a name, another name for that datastore
returns `AlreadyAliased`.

Completion comes from the claim's own acknowledgement, not from an optimistic
local lookup. Reconnect preserves submission identity, waits for the old session
to close, and resubmits only an unaccepted claim. This also works for an
already-published datastore and a retry after conflict. Reaching the reconnect
deadline returns an interruption error rather than leaving callers waiting.
BEAM's runtime-call timeout is ten seconds; a timeout or interruption does not
cancel a claim that the server may already have accepted.

Published summaries retain successful alias targets as root datastores so
upstream and native readers can resolve them after reload. Pending alias claims
are not part of pending-tree checkpoints: settle them before capture.

## Limits

See the [client compatibility matrix](shared-tree-client-compatibility.md)
for the upstream API inventory, evidence, and prioritized gaps.

Native writers produce full summaries, not incremental summaries. Memory use
depends on attached and retained detached content, pending edits, and the
collaboration window. History can trim as the minimum sequence advances, but
there is no published capacity, throughput, or bounded-memory guarantee.

Native map-wide clear, array schema evolution, staged upgrades,
unknown-field adapters, data migration, shared or persisted branching,
persisted undo stacks, and incremental summaries remain deferred. Transaction,
undo/redo, handle-valued leaves, and runtime-local branch support are limited as
described above.
The missing clear helper does not establish a distinct incompatible wire
operation: upstream composes transactional per-key deletes, but that exact
upstream scenario does not yet have dedicated interoperability proof.
The compatibility claim also excludes additional upstream package versions.
Default and declared-layout creation and the live attachment graph are available.
Arbitrary container layouts, automatic application history management, and
automatic disk journaling remain outside the profile. Explicit restart
checkpoints cover the pending-tree boundary described above.

## SharedTree checks

The `SharedTree native` CI job runs on pushes to `main`, manual dispatches on
`main`, and release validation after a release PR merges into `main`. It does
not run on unmerged PRs or other branches. General workspace PR tests remain
unchanged. The long-running `SharedTree interoperability` workflow runs only
by manual dispatch on `main`. The native job prepares and verifies the pinned
source, builds and
tests both native targets, then runs the source/generator/gate validator
selection. It does not run the live service suite. The manual workflow performs
the same source and native preparation, captures the genuine pinned source
artifact, then runs the complete serialized Node inventory. It owns isolated
pinned Floodgate runs for the legacy matrices, native creation, declared
layouts, handle lifecycle, checkpoint recovery, aliases, and inbound runtime
compression.

The compression extension accepts the pinned Fluid 3.1.0 client's inbound LZ4
singleton and grouped batches, per-sender chunked LZ4 messages, empty final
chunks, and retained `/.chunks` prefixes. Packed/reassembled and decoded data
are each limited to 16 MiB; retained prefixes are limited to 16 MiB total, 64
open streams, and 128 chunks per stream. Native submissions stay uncompressed.
Other algorithms, unmarked packed contents, legacy multi-message compressed
arrays, nested compression, missing prefixes, and incremental FieldBatch
chunks remain excluded. The separate extension profile is
`1c14161270e64cae5ea429a5c3bf69dac0653624d7b0ad4ad4df4ddea026ce7c`;
the legacy profile remains frozen at
`29fe106785ec1705cd1ac4d45de8e88f9a6cc89487c3b7cd1df6ad65b318b1de`.

| Command | Checks |
| --- | --- |
| `just shared-tree-test` | Both native suites, storage/facade coverage, and HTTP/bootstrap/creation smokes. |
| `npm --prefix tools/shared-tree-oracle test` | The unrestricted Oracle, report-validator, recipe, and real-service inventory, serialized because service files share one owned Erlang shipment. |
| `just shared-tree-oracle-check` | Pinned upstream regeneration against committed fixtures. |
| `just shared-tree-compression-interop` | Both focused native compression suites, deterministic extension-corpus verification, and 12 default-setting live cells across JavaScript and BEAM. |
| `just shared-tree-interop` | The existing object/map/array/schema/Identifier service profile and its 300 seeded schedules. |
| `just shared-tree-create-interop` | Object, array, and Identifier creation by JavaScript and BEAM, each loaded by fresh JavaScript, BEAM, and upstream readers: eighteen cells. |
| `just shared-tree-layout-interop` | Declared initial graphs: twelve creator/checkpoint/reader cells with continued array moves. |
| `just shared-tree-lifecycle-interop` | Seven handle-lifecycle sections, 27 writer/checkpoint/reader reload cells, and 300 handle schedules at seed 42. |
| `just shared-tree-recovery-interop` | Thirty-two crash/restart cells, including partial acceptance and a second crash after continued editing. |
| `just shared-tree-alias-interop` | Sixteen alias publication, conflict, retry, and reconnect cells. |
| `just shared-tree-interop-deep` | Manual 7,500-schedule run through the same coordinator. |

See the [oracle README](../tools/shared-tree-oracle/README.md#run) for prerequisites,
evidence artifacts, and failure replay. These checks prove the declared profile;
they do not expand the compatibility claim. The latest accepted compression run
is local run `a97eb0f7-bc49-4df4-a5e3-b270c355d4c3` with 12/12 cells and no
skips. No hosted compression execution is claimed.
