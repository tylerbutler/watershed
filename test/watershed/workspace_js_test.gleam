//// JavaScript workspace persistence adapter tests.
////
//// The sluice controls delivery and the runtime's logical clock. Tests
//// observe each callback before they return.

@target(javascript)
import gleam/dynamic/decode
@target(javascript)
import gleam/json
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{None, Some}
@target(javascript)
import test_support/expect
@target(javascript)
import watershed/workspace_test as fixture

@target(javascript)
import watershed
@target(javascript)
import watershed/component
@target(javascript)
import watershed/handle
@target(javascript)
import watershed/port
@target(javascript)
import watershed/port_graph
@target(javascript)
import watershed/runtime
@target(javascript)
import watershed/schema
@target(javascript)
import watershed/sluice_js
@target(javascript)
import watershed/transport_js
@target(javascript)
import watershed/workspace
@target(javascript)
import watershed/workspace_js

@target(javascript)
type Root

@target(javascript)
fn workspace_field() -> schema.ChildField(Root, workspace.WorkspaceSchema) {
  schema.child_field("workspace")
}

@target(javascript)
fn descriptor(
  kind: String,
  output_id: String,
  input_id: String,
) -> component.Descriptor(Nil, Nil) {
  component.descriptor(
    kind: kind,
    version: 1,
    config_decoder: decode.success(Nil),
    start: fn(_, _) { Ok(Nil) },
    ports: [
      port.output_descriptor(port.output(output_id, "item@1", json.string)),
      port.input_descriptor(port.local_input(input_id, "item@1", decode.string)),
    ],
  )
}

@target(javascript)
fn catalog() -> component.Catalog(Nil, Nil) {
  let assert Ok(with_tasks) =
    component.register(
      component.new_catalog(),
      descriptor("tasks", "selected", "select"),
    )
  let assert Ok(catalog) =
    component.register(with_tasks, descriptor("notes", "focused", "focus"))
  catalog
}

@target(javascript)
fn start(name: String) -> sluice_js.Sluice {
  sluice_js.start(tenant: "default", document: name)
}

@target(javascript)
fn connect(sluice: sluice_js.Sluice, user: String) -> watershed.Document(Root) {
  sluice_js.connect(sluice, user_id: user)
}

@target(javascript)
/// Bootstrap a workspace and acknowledge its complete subtree.
fn seed(
  sluice: sluice_js.Sluice,
  document: watershed.Document(Root),
) -> workspace_js.Workspace(Root) {
  let outcome = transport_js.new_cell(None)
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(result) { transport_js.set_cell(outcome, Some(result)) },
  )
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  let assert Some(Ok(store)) = transport_js.get_cell(outcome)
  store
}

@target(javascript)
fn workspace_map(
  document: watershed.Document(Root),
) -> watershed.TypedMap(workspace.WorkspaceSchema) {
  let assert Ok(Some(map)) =
    watershed.resolve_child(
      document,
      watershed.root_typed(document),
      workspace_field(),
    )
  map
}

@target(javascript)
fn raw_manifest(document: watershed.Document(Root)) -> watershed.SharedMap {
  let assert Ok(Some(manifest)) =
    watershed.resolve_map_field(
      document,
      workspace_map(document),
      workspace.manifest_field(),
    )
  manifest
}

@target(javascript)
fn raw_layout(document: watershed.Document(Root)) -> watershed.SequenceCrdt {
  let assert Ok(Some(layout)) =
    watershed.resolve_sequence_crdt_field(
      document,
      workspace_map(document),
      workspace.layout_field(),
    )
  layout
}

@target(javascript)
pub fn cold_bootstrap_race_reopens_one_winning_workspace_test() -> Nil {
  let sluice = start("workspace-js-cold-race")
  let document_a = connect(sluice, "user-a")
  let document_b = connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let _store_a = seed(sluice, document_a)
  let _store_b = seed(sluice, document_b)
  sluice_js.settle(sluice)

  watershed.get(watershed.root(document_a), "workspace")
  |> expect.to_equal(watershed.get(watershed.root(document_b), "workspace"))
  let assert Ok(winner_a) =
    workspace_js.resolve(
      document_a,
      watershed.root_typed(document_a),
      workspace_field(),
    )
  let assert Ok(winner_b) =
    workspace_js.resolve(
      document_b,
      watershed.root_typed(document_b),
      workspace_field(),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      winner_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  sluice_js.settle(sluice)
  workspace.layout(workspace_js.read(winner_b, catalog()))
  |> expect.to_equal(["tasks-1"])
}

@target(javascript)
pub fn ensure_acknowledges_a_complete_workspace_topology_test() -> Nil {
  let sluice = start("workspace-js-ensure-create")
  let document = connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let outcome = transport_js.new_cell(None)
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(result) { transport_js.set_cell(outcome, Some(result)) },
  )

  transport_js.get_cell(outcome) |> expect.to_equal(None)
  let assert Ok(_) =
    workspace_js.resolve(
      document,
      watershed.root_typed(document),
      workspace_field(),
    )
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  let assert Some(Ok(store)) = transport_js.get_cell(outcome)
  workspace.layout(workspace_js.read(store, catalog())) |> expect.to_equal([])

  // Only the complete workspace subtree is reachable from the root.
  watershed.keys(watershed.root(document)) |> expect.to_equal(["workspace"])
  let assert Ok(_) =
    workspace_js.resolve(
      document,
      watershed.root_typed(document),
      workspace_field(),
    )
  Nil
}

@target(javascript)
pub fn ensure_adopts_an_existing_workspace_synchronously_test() -> Nil {
  let sluice = start("workspace-js-ensure-adopt")
  let document_a = connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store_a = seed(sluice, document_a)
  let assert Ok(_) =
    workspace_js.add_instance(
      store_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  sluice_js.settle(sluice)

  let document_b = connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let outcome = transport_js.new_cell(None)
  workspace_js.ensure(
    document_b,
    watershed.root_typed(document_b),
    workspace_field(),
    fn(result) { transport_js.set_cell(outcome, Some(result)) },
  )

  // The workspace child and its three channels already exist and are
  // attached, so every step above resolves through the fast, timer-free path
  // and `done` runs before this line does.
  let assert Some(Ok(store_b)) = transport_js.get_cell(outcome)
  workspace.layout(workspace_js.read(store_b, catalog()))
  |> expect.to_equal(["tasks-1"])
}

@target(javascript)
pub fn workspace_lifecycle_converges_and_preserves_deleted_data_test() -> Nil {
  let sluice = start("workspace-js-lifecycle")
  let document_a = connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store_a = seed(sluice, document_a)
  sluice_js.settle(sluice)

  let assert Ok(tasks_child) =
    workspace_js.add_instance(
      store_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store_a,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )
  watershed.set(tasks_child, "kept", json.string("yes"))
  let edge =
    port_graph.connection(
      "tasks-notes",
      port_graph.PortRef("tasks-1", "selected"),
      port_graph.PortRef("notes-1", "focus"),
    )
  workspace_js.add_connection(store_a, catalog(), edge)
  |> expect.to_equal(Ok(Nil))
  sluice_js.settle(sluice)

  let document_b = connect(sluice, "user-b")
  sluice_js.settle(sluice)
  let assert Ok(store_b) =
    workspace_js.resolve(
      document_b,
      watershed.root_typed(document_b),
      workspace_field(),
    )
  workspace.layout(workspace_js.read(store_b, catalog()))
  |> expect.to_equal(["tasks-1", "notes-1"])

  workspace_js.move_instance(store_a, catalog(), "notes-1", 0)
  |> expect.to_equal(Ok(Nil))
  sluice_js.settle(sluice)
  workspace.layout(workspace_js.read(store_b, catalog()))
  |> expect.to_equal(["notes-1", "tasks-1"])

  let child_handle = watershed.handle_of(tasks_child)
  workspace_js.delete_instance(store_a, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))
  // Deletion is idempotent: repeating it must not fail or double-delete.
  workspace_js.delete_instance(store_a, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))
  sluice_js.settle(sluice)

  let snapshot_b = workspace_js.read(store_b, catalog())
  workspace.layout(snapshot_b) |> expect.to_equal(["notes-1"])
  port_graph.connections(workspace.graph(snapshot_b))
  |> expect.to_equal([])
  let assert Ok(preserved) = watershed.resolve(document_b, child_handle)
  watershed.get(preserved, "kept")
  |> expect.to_equal(Ok(json.string("yes")))
}

@target(javascript)
pub fn concurrent_cycle_keeps_raw_edges_and_one_effective_edge_test() -> Nil {
  let sluice = start("workspace-js-cycle")
  let document_a = connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store_a = seed(sluice, document_a)
  sluice_js.settle(sluice)
  let document_b = connect(sluice, "user-b")
  sluice_js.settle(sluice)
  let assert Ok(store_b) =
    workspace_js.resolve(
      document_b,
      watershed.root_typed(document_b),
      workspace_field(),
    )

  let assert Ok(_) =
    workspace_js.add_instance(
      store_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store_a,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )
  sluice_js.settle(sluice)

  let forward =
    port_graph.connection(
      "a-forward",
      port_graph.PortRef("tasks-1", "selected"),
      port_graph.PortRef("notes-1", "focus"),
    )
  let reverse =
    port_graph.connection(
      "b-reverse",
      port_graph.PortRef("notes-1", "focused"),
      port_graph.PortRef("tasks-1", "select"),
    )
  workspace_js.add_connection(store_a, catalog(), forward)
  |> expect.to_equal(Ok(Nil))
  workspace_js.add_connection(store_b, catalog(), reverse)
  |> expect.to_equal(Ok(Nil))
  sluice_js.settle(sluice)

  let snapshot_a = workspace_js.read(store_a, catalog())
  let snapshot_b = workspace_js.read(store_b, catalog())
  workspace.raw_connections(snapshot_a) |> list.length |> expect.to_equal(2)
  port_graph.connections(workspace.graph(snapshot_a))
  |> list.map(fn(connection) { connection.id })
  |> expect.to_equal(["a-forward"])
  port_graph.connections(workspace.graph(snapshot_b))
  |> list.map(fn(connection) { connection.id })
  |> expect.to_equal(["a-forward"])
  workspace.diagnostics(snapshot_a)
  |> list.any(fn(diagnostic) {
    diagnostic == workspace.InvalidGraph(port_graph.Cycle("b-reverse"))
  })
  |> expect.to_be_true()
}

@target(javascript)
pub fn delete_removes_duplicate_layout_entries_and_incident_edges_test() -> Nil {
  let sluice = start("workspace-js-duplicate-cleanup")
  let document = connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = seed(sluice, document)

  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )

  // A stray write duplicates the layout reference to "tasks-1"; deletion must
  // remove every occurrence, not just the effective one.
  let layout = raw_layout(document)
  watershed.sequence_crdt_insert(
    layout,
    watershed.sequence_crdt_length(layout),
    json.string("tasks-1"),
  )
  |> expect.to_equal(Ok(Nil))

  let edge =
    port_graph.connection(
      "tasks-notes",
      port_graph.PortRef("tasks-1", "selected"),
      port_graph.PortRef("notes-1", "focus"),
    )
  workspace_js.add_connection(store, catalog(), edge)
  |> expect.to_equal(Ok(Nil))

  workspace_js.delete_instance(store, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))

  let snapshot = workspace_js.read(store, catalog())
  workspace.layout(snapshot) |> expect.to_equal(["notes-1"])
  watershed.sequence_crdt_values(layout)
  |> expect.to_equal([json.string("notes-1")])
  port_graph.connections(workspace.graph(snapshot))
  |> expect.to_equal([])
}

@target(javascript)
pub fn delete_cleans_references_when_manifest_is_already_missing_test() -> Nil {
  let sluice = start("workspace-js-delete-retry")
  let document = connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = seed(sluice, document)
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  sluice_js.settle(sluice)

  // A first attempt can remove the manifest before it finishes cleanup.
  watershed.delete(raw_manifest(document), "tasks-1")

  workspace_js.delete_instance(store, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))
  workspace.layout(workspace_js.read(store, catalog()))
  |> expect.to_equal([])
}

@target(javascript)
pub fn move_collapses_stale_layout_copy_test() -> Nil {
  let sluice = start("workspace-js-move-duplicate")
  let document = connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = seed(sluice, document)
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "tasks-2",
      "tasks",
      1,
      json.null(),
    )
  let layout = raw_layout(document)
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(layout, 2, json.string("tasks-1"))

  workspace_js.move_instance(store, catalog(), "tasks-1", 2)
  |> expect.to_equal(Ok(Nil))
  workspace.layout(workspace_js.read(store, catalog()))
  |> expect.to_equal(["notes-1", "tasks-2", "tasks-1"])
}

@target(javascript)
fn exhaust_wait(sluice: sluice_js.Sluice) -> Nil {
  list.repeat(Nil, 30)
  |> list.each(fn(_) { sluice_js.advance(sluice, 200) })
}

@target(javascript)
pub fn ensure_waits_for_initial_sync_and_adopts_replayed_workspace_test() -> Nil {
  let sluice = start("workspace-js-handshake")
  let author = connect(sluice, "author")
  sluice_js.settle(sluice)
  let store = seed(sluice, author)
  let assert Ok(_) =
    workspace_js.add_instance(store, catalog(), "kept", "tasks", 1, json.null())
  sluice_js.settle(sluice)
  let peer = connect(sluice, "reader")
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    peer,
    watershed.root_typed(peer),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  watershed.entries(watershed.root(peer)) |> expect.to_equal([])
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  let assert [Ok(adopted)] = transport_js.get_cell(outcomes)
  workspace.layout(workspace_js.read(adopted, catalog()))
  |> expect.to_equal(["kept"])
  exhaust_wait(sluice)
  list.length(transport_js.get_cell(outcomes)) |> expect.to_equal(1)
  watershed.close(author)
  watershed.close(peer)
}

@target(javascript)
pub fn ensure_times_out_without_seeding_after_late_initial_sync_test() -> Nil {
  let sluice = start("workspace-js-handshake-timeout")
  let document = connect(sluice, "author")
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  exhaust_wait(sluice)
  let assert [Error(workspace_js.StorageError(_))] =
    transport_js.get_cell(outcomes)
  sluice_js.settle(sluice)
  exhaust_wait(sluice)
  watershed.keys(watershed.root(document)) |> expect.to_equal([])
  list.length(transport_js.get_cell(outcomes)) |> expect.to_equal(1)
  watershed.close(document)
}

@target(javascript)
pub fn ensure_returns_the_competing_root_winner_after_seed_sync_test() -> Nil {
  let sluice = start("workspace-js-winning-handle")
  let a = connect(sluice, "a")
  let b = connect(sluice, "b")
  sluice_js.settle(sluice)
  let outcomes_a = transport_js.new_cell([])
  let outcomes_b = transport_js.new_cell([])
  workspace_js.ensure(
    a,
    watershed.root_typed(a),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes_a, [
        outcome,
        ..transport_js.get_cell(outcomes_a)
      ])
    },
  )
  workspace_js.ensure(
    b,
    watershed.root_typed(b),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes_b, [
        outcome,
        ..transport_js.get_cell(outcomes_b)
      ])
    },
  )
  transport_js.get_cell(outcomes_a) |> expect.to_equal([])
  transport_js.get_cell(outcomes_b) |> expect.to_equal([])
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  let assert [Ok(store_a)] = transport_js.get_cell(outcomes_a)
  let assert [Ok(store_b)] = transport_js.get_cell(outcomes_b)
  let assert Ok(_) =
    workspace_js.add_instance(
      store_a,
      catalog(),
      "shared",
      "tasks",
      1,
      json.null(),
    )
  sluice_js.settle(sluice)
  workspace.layout(workspace_js.read(store_b, catalog()))
  |> expect.to_equal(["shared"])
  let assert Ok(winner) =
    workspace_js.resolve(b, watershed.root_typed(b), workspace_field())
  workspace.layout(workspace_js.read(winner, catalog()))
  |> expect.to_equal(["shared"])
  exhaust_wait(sluice)
  list.length(transport_js.get_cell(outcomes_a)) |> expect.to_equal(1)
  list.length(transport_js.get_cell(outcomes_b)) |> expect.to_equal(1)
  watershed.close(a)
  watershed.close(b)
}

@target(javascript)
fn manual_document(
  clock: sluice_js.Sluice,
) -> #(watershed.Document(Root), runtime.TransportCallbacks) {
  let reference = transport_js.new_cell(None)
  let document =
    watershed.connect_via(
      tenant: "default",
      document: "workspace-attach",
      user_id: "reader",
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(_, _) { Nil },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(_) { Nil },
    )
  runtime.set_scheduler(
    watershed.runtime_of(document),
    sluice_js.scheduler(clock),
  )
  let assert Some(callbacks) = transport_js.get_cell(reference)
  callbacks.on_event(
    "connect_document_success",
    json.to_string(fixture.workspace_connected()),
  )
  watershed.is_synced(document) |> expect.to_be_true()
  #(document, callbacks)
}

@target(javascript)
fn deliver(
  callbacks: runtime.TransportCallbacks,
  sequence: Int,
  contents: json.Json,
) -> Nil {
  callbacks.on_event(
    "op",
    fixture.workspace_frame(sequence, contents) |> json.to_string,
  )
}

@target(javascript)
pub fn ensure_retries_each_nested_mid_attach_channel_without_seeding_test() -> Nil {
  let clock = start("workspace-js-nested-clock")
  let #(document, callbacks) = manual_document(clock)
  let entries = [
    #("manifest", handle.encode_handle("watershed/manifest")),
    #("layout", handle.encode_handle("watershed/layout")),
    #("connections", handle.encode_handle("watershed/connections")),
  ]
  deliver(
    callbacks,
    1,
    fixture.workspace_map_attach("watershed/workspace", entries),
  )
  deliver(
    callbacks,
    2,
    fixture.workspace_field_write(
      "watershed/root",
      "workspace",
      "watershed/workspace",
    ),
  )
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  sluice_js.advance(clock, 200)
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  deliver(callbacks, 3, fixture.workspace_map_attach("watershed/manifest", []))
  sluice_js.advance(clock, 200)
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  deliver(callbacks, 4, fixture.workspace_sequence_attach("watershed/layout"))
  sluice_js.advance(clock, 200)
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  deliver(
    callbacks,
    5,
    fixture.workspace_sequence_attach("watershed/connections"),
  )
  sluice_js.advance(clock, 200)
  let assert [Ok(store)] = transport_js.get_cell(outcomes)
  workspace.layout(workspace_js.read(store, catalog())) |> expect.to_equal([])
  watershed.entries(watershed.untyped(workspace_map(document)))
  |> expect.to_equal(entries)
  watershed.is_synced(document) |> expect.to_be_true()
  exhaust_wait(clock)
  list.length(transport_js.get_cell(outcomes)) |> expect.to_equal(1)
  watershed.close(document)
}

@target(javascript)
pub fn ensure_waits_for_missing_nested_fields_and_does_not_repair_them_test() -> Nil {
  let clock = start("workspace-js-missing-clock")
  let #(document, callbacks) = manual_document(clock)
  deliver(callbacks, 1, fixture.workspace_map_attach("watershed/workspace", []))
  deliver(
    callbacks,
    2,
    fixture.workspace_field_write(
      "watershed/root",
      "workspace",
      "watershed/workspace",
    ),
  )
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  sluice_js.advance(clock, 200)
  watershed.keys(watershed.untyped(workspace_map(document)))
  |> expect.to_equal([])
  deliver(callbacks, 3, fixture.workspace_map_attach("watershed/manifest", []))
  deliver(callbacks, 4, fixture.workspace_sequence_attach("watershed/layout"))
  deliver(
    callbacks,
    5,
    fixture.workspace_sequence_attach("watershed/connections"),
  )
  deliver(
    callbacks,
    6,
    fixture.workspace_field_write(
      "watershed/workspace",
      "manifest",
      "watershed/manifest",
    ),
  )
  deliver(
    callbacks,
    7,
    fixture.workspace_field_write(
      "watershed/workspace",
      "layout",
      "watershed/layout",
    ),
  )
  deliver(
    callbacks,
    8,
    fixture.workspace_field_write(
      "watershed/workspace",
      "connections",
      "watershed/connections",
    ),
  )
  sluice_js.advance(clock, 200)
  let assert [Ok(store)] = transport_js.get_cell(outcomes)
  workspace.layout(workspace_js.read(store, catalog())) |> expect.to_equal([])
  watershed.is_synced(document) |> expect.to_be_true()
  watershed.close(document)
}

@target(javascript)
pub fn ensure_times_out_on_missing_nested_channels_without_repair_test() -> Nil {
  let clock = start("workspace-js-missing-timeout")
  let #(document, callbacks) = manual_document(clock)
  deliver(callbacks, 1, fixture.workspace_map_attach("watershed/workspace", []))
  deliver(
    callbacks,
    2,
    fixture.workspace_field_write(
      "watershed/root",
      "workspace",
      "watershed/workspace",
    ),
  )
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  exhaust_wait(clock)
  let assert [Error(workspace_js.StorageError(_))] =
    transport_js.get_cell(outcomes)
  watershed.keys(watershed.untyped(workspace_map(document)))
  |> expect.to_equal([])
  watershed.is_synced(document) |> expect.to_be_true()
  exhaust_wait(clock)
  list.length(transport_js.get_cell(outcomes)) |> expect.to_equal(1)
  watershed.close(document)
}

@target(javascript)
pub fn ensure_rejects_a_foreign_root_before_waiting_test() -> Nil {
  let rig = start("workspace-js-foreign-root")
  let author = connect(rig, "author")
  sluice_js.settle(rig)
  let _store = seed(rig, author)
  let peer = connect(rig, "reader")
  let before = watershed.entries(watershed.root(author))
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    peer,
    watershed.root_typed(author),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  let assert [Error(workspace_js.StorageError(_))] =
    transport_js.get_cell(outcomes)
  watershed.entries(watershed.root(author)) |> expect.to_equal(before)
  watershed.entries(watershed.root(peer)) |> expect.to_equal([])
  exhaust_wait(rig)
  list.length(transport_js.get_cell(outcomes)) |> expect.to_equal(1)
  watershed.close(author)
  watershed.close(peer)
}

@target(javascript)
pub fn ensure_does_not_return_an_unacknowledged_workspace_test() -> Nil {
  let sluice = start("workspace-js-seed-timeout")
  let document = connect(sluice, "author")
  sluice_js.settle(sluice)
  let outcomes = transport_js.new_cell([])
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    },
  )
  transport_js.get_cell(outcomes) |> expect.to_equal([])
  // The submitted subtree is complete even before its acknowledgement.
  let assert Ok(_) =
    workspace_js.resolve(
      document,
      watershed.root_typed(document),
      workspace_field(),
    )
  exhaust_wait(sluice)
  let assert [Error(workspace_js.StorageError(_))] =
    transport_js.get_cell(outcomes)
  sluice_js.settle(sluice)
  exhaust_wait(sluice)
  list.length(transport_js.get_cell(outcomes)) |> expect.to_equal(1)
  watershed.close(document)
}
