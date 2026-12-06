@target(erlang)
import gleam/dynamic/decode
@target(erlang)
import gleam/erlang/process
@target(erlang)
import gleam/json
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{Some}
@target(erlang)
import test_support/expect
@target(erlang)
import watershed/component
@target(erlang)
import watershed/handle
@target(erlang)
import watershed/port
@target(erlang)
import watershed/port_graph
@target(erlang)
import watershed/runtime_beam
@target(erlang)
import watershed/schema
@target(erlang)
import watershed/sluice
@target(erlang)
import watershed/workspace
@target(erlang)
import watershed/workspace_beam
@target(erlang)
import watershed/workspace_test as fixture
@target(erlang)
import watershed_beam

@target(erlang)
type Root

@target(erlang)
fn workspace_field() -> schema.ChildField(Root, workspace.WorkspaceSchema) {
  schema.child_field("workspace")
}

@target(erlang)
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

@target(erlang)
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

@target(erlang)
fn start(name: String) -> sluice.Sluice {
  let assert Ok(sluice) = sluice.start(tenant: "default", document: name)
  sluice
}

@target(erlang)
fn connect(
  sluice: sluice.Sluice,
  user: String,
) -> watershed_beam.Document(Root) {
  let assert Ok(document) = sluice.connect(sluice, user)
  document
}

@target(erlang)
fn settle_until(
  rig: sluice.Sluice,
  reply: process.Subject(a),
  attempts: Int,
) -> a {
  sluice.settle(rig)
  case process.receive(reply, 20) {
    Ok(value) -> value
    Error(Nil) if attempts > 0 -> settle_until(rig, reply, attempts - 1)
    Error(Nil) -> panic as "workspace ensure did not complete"
  }
}

@target(erlang)
fn seed(
  rig: sluice.Sluice,
  document: watershed_beam.Document(Root),
) -> Result(workspace_beam.Workspace(Root), workspace_beam.WorkspaceError) {
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          document,
          watershed_beam.root_typed(document),
          workspace_field(),
        ),
      )
    })
  settle_until(rig, reply, 100)
}

@target(erlang)
pub fn cold_bootstrap_race_reopens_one_winning_workspace_test() -> Nil {
  let sluice = start("workspace-beam-cold-race")
  let document_a = connect(sluice, "user-a")
  let document_b = connect(sluice, "user-b")
  sluice.settle(sluice)

  let assert Ok(_) = seed(sluice, document_a)
  let assert Ok(_) = seed(sluice, document_b)
  sluice.settle(sluice)

  watershed_beam.get(watershed_beam.root(document_a), "workspace")
  |> expect.to_equal(watershed_beam.get(
    watershed_beam.root(document_b),
    "workspace",
  ))
  let assert Ok(winner_a) =
    workspace_beam.resolve(
      document_a,
      watershed_beam.root_typed(document_a),
      workspace_field(),
    )
  let assert Ok(winner_b) =
    workspace_beam.resolve(
      document_b,
      watershed_beam.root_typed(document_b),
      workspace_field(),
    )
  let assert Ok(_) =
    workspace_beam.add_instance(
      winner_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  sluice.settle(sluice)
  workspace.layout(workspace_beam.read(winner_b, catalog()))
  |> expect.to_equal(["tasks-1"])
}

// docs:snippet-start foundations-workspaces-preservation-test
@target(erlang)
pub fn workspace_lifecycle_converges_and_preserves_deleted_data_test() -> Nil {
  let sluice = start("workspace-beam-lifecycle")
  let document_a = connect(sluice, "user-a")
  sluice.settle(sluice)
  let assert Ok(store_a) = seed(sluice, document_a)
  sluice.settle(sluice)

  let assert Ok(tasks_child) =
    workspace_beam.add_instance(
      store_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_beam.add_instance(
      store_a,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )
  watershed_beam.set(tasks_child, "kept", json.string("yes"))
  let edge =
    port_graph.connection(
      "tasks-notes",
      port_graph.PortRef("tasks-1", "selected"),
      port_graph.PortRef("notes-1", "focus"),
    )
  workspace_beam.add_connection(store_a, catalog(), edge)
  |> expect.to_equal(Ok(Nil))
  sluice.settle(sluice)

  let document_b = connect(sluice, "user-b")
  sluice.settle(sluice)
  let assert Ok(store_b) =
    workspace_beam.resolve(
      document_b,
      watershed_beam.root_typed(document_b),
      workspace_field(),
    )
  workspace.layout(workspace_beam.read(store_b, catalog()))
  |> expect.to_equal(["tasks-1", "notes-1"])

  workspace_beam.move_instance(store_a, catalog(), "notes-1", 0)
  |> expect.to_equal(Ok(Nil))
  sluice.settle(sluice)
  workspace.layout(workspace_beam.read(store_b, catalog()))
  |> expect.to_equal(["notes-1", "tasks-1"])

  let child_handle = watershed_beam.handle_of(tasks_child)
  workspace_beam.delete_instance(store_a, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))
  workspace_beam.delete_instance(store_a, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))
  sluice.settle(sluice)

  let snapshot_b = workspace_beam.read(store_b, catalog())
  workspace.layout(snapshot_b) |> expect.to_equal(["notes-1"])
  port_graph.connections(workspace.graph(snapshot_b))
  |> expect.to_equal([])
  let assert Ok(preserved) = watershed_beam.resolve(document_b, child_handle)
  watershed_beam.get(preserved, "kept")
  |> expect.to_equal(Ok(json.string("yes")))
}

// docs:snippet-end foundations-workspaces-preservation-test

@target(erlang)
pub fn concurrent_cycle_keeps_raw_edges_and_one_effective_edge_test() -> Nil {
  let sluice = start("workspace-beam-cycle")
  let document_a = connect(sluice, "user-a")
  sluice.settle(sluice)
  let assert Ok(store_a) = seed(sluice, document_a)
  sluice.settle(sluice)
  let document_b = connect(sluice, "user-b")
  sluice.settle(sluice)
  let assert Ok(store_b) =
    workspace_beam.resolve(
      document_b,
      watershed_beam.root_typed(document_b),
      workspace_field(),
    )

  let assert Ok(_) =
    workspace_beam.add_instance(
      store_a,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_beam.add_instance(
      store_a,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )
  sluice.settle(sluice)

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
  workspace_beam.add_connection(store_a, catalog(), forward)
  |> expect.to_equal(Ok(Nil))
  workspace_beam.add_connection(store_b, catalog(), reverse)
  |> expect.to_equal(Ok(Nil))
  sluice.settle(sluice)

  let snapshot_a = workspace_beam.read(store_a, catalog())
  let snapshot_b = workspace_beam.read(store_b, catalog())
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

@target(erlang)
pub fn delete_cleans_references_when_manifest_is_already_missing_test() -> Nil {
  let sluice = start("workspace-beam-delete-retry")
  let document = connect(sluice, "user-a")
  sluice.settle(sluice)
  let assert Ok(store) = seed(sluice, document)
  let assert Ok(_) =
    workspace_beam.add_instance(
      store,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  sluice.settle(sluice)

  // A first attempt can remove the manifest before it finishes cleanup.
  let root = watershed_beam.root_typed(document)
  let assert Ok(Some(workspace_map)) =
    watershed_beam.resolve_child(document, root, workspace_field())
  let assert Ok(Some(manifest)) =
    watershed_beam.resolve_map_field(
      document,
      workspace_map,
      workspace.manifest_field(),
    )
  watershed_beam.delete(manifest, "tasks-1")

  workspace_beam.delete_instance(store, catalog(), "tasks-1")
  |> expect.to_equal(Ok(Nil))
  workspace.layout(workspace_beam.read(store, catalog()))
  |> expect.to_equal([])
}

@target(erlang)
pub fn move_collapses_stale_layout_copy_test() -> Nil {
  let sluice = start("workspace-beam-move-duplicate")
  let document = connect(sluice, "user-a")
  sluice.settle(sluice)
  let assert Ok(store) = seed(sluice, document)
  let assert Ok(_) =
    workspace_beam.add_instance(
      store,
      catalog(),
      "tasks-1",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_beam.add_instance(
      store,
      catalog(),
      "notes-1",
      "notes",
      1,
      json.null(),
    )
  let assert Ok(_) =
    workspace_beam.add_instance(
      store,
      catalog(),
      "tasks-2",
      "tasks",
      1,
      json.null(),
    )
  let assert Ok(Some(map)) =
    watershed_beam.resolve_child(
      document,
      watershed_beam.root_typed(document),
      workspace_field(),
    )
  let assert Ok(Some(layout)) =
    watershed_beam.resolve_sequence_crdt_field(
      document,
      map,
      workspace.layout_field(),
    )
  let assert Ok(Nil) =
    watershed_beam.sequence_crdt_insert(layout, 2, json.string("tasks-1"))

  workspace_beam.move_instance(store, catalog(), "tasks-1", 2)
  |> expect.to_equal(Ok(Nil))
  workspace.layout(workspace_beam.read(store, catalog()))
  |> expect.to_equal(["notes-1", "tasks-2", "tasks-1"])
}

@target(erlang)
pub fn ensure_waits_for_initial_sync_and_adopts_replayed_workspace_test() -> Nil {
  let rig = start("workspace-beam-handshake")
  let author = connect(rig, "author")
  sluice.settle(rig)
  let assert Ok(store) = seed(rig, author)
  let assert Ok(_) =
    workspace_beam.add_instance(
      store,
      catalog(),
      "kept",
      "tasks",
      1,
      json.null(),
    )
  sluice.settle(rig)
  let peer = connect(rig, "reader")
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          peer,
          watershed_beam.root_typed(peer),
          workspace_field(),
        ),
      )
    })
  process.receive(reply, 50) |> expect.to_equal(Error(Nil))
  watershed_beam.keys(watershed_beam.root(peer)) |> expect.to_equal([])
  let assert Ok(adopted) = settle_until(rig, reply, 100)
  workspace.layout(workspace_beam.read(adopted, catalog()))
  |> expect.to_equal(["kept"])
  watershed_beam.close(author)
  watershed_beam.close(peer)
}

@target(erlang)
pub fn ensure_times_out_without_seeding_after_late_initial_sync_test() -> Nil {
  let rig = start("workspace-beam-handshake-timeout")
  let document = connect(rig, "author")
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          document,
          watershed_beam.root_typed(document),
          workspace_field(),
        ),
      )
    })
  process.receive(reply, 50) |> expect.to_equal(Error(Nil))
  let assert Ok(Error(workspace_beam.StorageError(_))) =
    process.receive(reply, 6000)
  sluice.settle(rig)
  watershed_beam.keys(watershed_beam.root(document)) |> expect.to_equal([])
  watershed_beam.close(document)
}

@target(erlang)
pub fn ensure_does_not_return_an_unacknowledged_workspace_test() -> Nil {
  let rig = start("workspace-beam-seed-timeout")
  let document = connect(rig, "author")
  sluice.settle(rig)
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          document,
          watershed_beam.root_typed(document),
          workspace_field(),
        ),
      )
    })
  process.receive(reply, 50) |> expect.to_equal(Error(Nil))
  let assert Ok(_) =
    workspace_beam.resolve(
      document,
      watershed_beam.root_typed(document),
      workspace_field(),
    )
  let assert Ok(Error(workspace_beam.StorageError(_))) =
    process.receive(reply, 6000)
  sluice.settle(rig)
  watershed_beam.close(document)
}

@target(erlang)
fn await_seeded(document: watershed_beam.Document(Root), attempts: Int) -> Nil {
  case
    watershed_beam.has(watershed_beam.root(document), "workspace"),
    attempts
  {
    True, _ -> Nil
    False, 0 -> panic as "workspace seed was not submitted"
    False, _ -> {
      process.sleep(10)
      await_seeded(document, attempts - 1)
    }
  }
}

@target(erlang)
pub fn ensure_returns_the_competing_root_winner_after_seed_sync_test() -> Nil {
  let rig = start("workspace-beam-winning-handle")
  let a = connect(rig, "a")
  let b = connect(rig, "b")
  sluice.settle(rig)
  let reply_a = process.new_subject()
  let reply_b = process.new_subject()
  let _worker_a =
    process.spawn(fn() {
      process.send(
        reply_a,
        workspace_beam.ensure(
          a,
          watershed_beam.root_typed(a),
          workspace_field(),
        ),
      )
    })
  let _worker_b =
    process.spawn(fn() {
      process.send(
        reply_b,
        workspace_beam.ensure(
          b,
          watershed_beam.root_typed(b),
          workspace_field(),
        ),
      )
    })
  await_seeded(a, 100)
  await_seeded(b, 100)
  process.receive(reply_a, 0) |> expect.to_equal(Error(Nil))
  process.receive(reply_b, 0) |> expect.to_equal(Error(Nil))
  let assert Ok(store_a) = settle_until(rig, reply_a, 100)
  let assert Ok(store_b) = settle_until(rig, reply_b, 100)
  let assert Ok(_) =
    workspace_beam.add_instance(
      store_a,
      catalog(),
      "shared",
      "tasks",
      1,
      json.null(),
    )
  sluice.settle(rig)
  workspace.layout(workspace_beam.read(store_b, catalog()))
  |> expect.to_equal(["shared"])
  let assert Ok(winner) =
    workspace_beam.resolve(b, watershed_beam.root_typed(b), workspace_field())
  workspace.layout(workspace_beam.read(winner, catalog()))
  |> expect.to_equal(["shared"])
  watershed_beam.close(a)
  watershed_beam.close(b)
}

@target(erlang)
fn manual_document() -> #(
  watershed_beam.Document(Root),
  runtime_beam.TransportCallbacks,
) {
  let reference = process.new_subject()
  let assert Ok(document) =
    watershed_beam.connect_via(
      tenant: "default",
      document: "workspace-attach",
      user_id: "reader",
      transport: runtime_beam.Transport(connect: fn(callbacks) {
        process.send(reference, callbacks)
      }),
    )
  let assert Ok(callbacks) = process.receive(reference, 1000)
  callbacks.on_ready(
    runtime_beam.TransportHandle(
      push: fn(_, _) { Ok(Nil) },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  callbacks.on_event("connect_document_success", fixture.workspace_connected())
  watershed_beam.is_synced(document) |> expect.to_be_true()
  #(document, callbacks)
}

@target(erlang)
fn deliver(
  callbacks: runtime_beam.TransportCallbacks,
  sequence: Int,
  contents: json.Json,
) -> Nil {
  callbacks.on_event("op", fixture.workspace_frame(sequence, contents))
}

@target(erlang)
fn workspace_map(document: watershed_beam.Document(Root)) {
  let assert Ok(Some(map)) =
    watershed_beam.resolve_child(
      document,
      watershed_beam.root_typed(document),
      workspace_field(),
    )
  map
}

@target(erlang)
pub fn ensure_retries_each_nested_mid_attach_channel_without_seeding_test() -> Nil {
  let #(document, callbacks) = manual_document()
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
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          document,
          watershed_beam.root_typed(document),
          workspace_field(),
        ),
      )
    })
  process.receive(reply, 50) |> expect.to_equal(Error(Nil))
  deliver(callbacks, 3, fixture.workspace_map_attach("watershed/manifest", []))
  process.receive(reply, 250) |> expect.to_equal(Error(Nil))
  deliver(callbacks, 4, fixture.workspace_sequence_attach("watershed/layout"))
  process.receive(reply, 250) |> expect.to_equal(Error(Nil))
  deliver(
    callbacks,
    5,
    fixture.workspace_sequence_attach("watershed/connections"),
  )
  let assert Ok(Ok(store)) = process.receive(reply, 1000)
  workspace.layout(workspace_beam.read(store, catalog())) |> expect.to_equal([])
  watershed_beam.entries(watershed_beam.untyped(workspace_map(document)))
  |> expect.to_equal(entries)
  watershed_beam.is_synced(document) |> expect.to_be_true()
  watershed_beam.close(document)
}

@target(erlang)
pub fn ensure_waits_for_missing_nested_fields_and_does_not_repair_them_test() -> Nil {
  let #(document, callbacks) = manual_document()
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
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          document,
          watershed_beam.root_typed(document),
          workspace_field(),
        ),
      )
    })
  process.receive(reply, 250) |> expect.to_equal(Error(Nil))
  watershed_beam.keys(watershed_beam.untyped(workspace_map(document)))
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
  let assert Ok(Ok(store)) = process.receive(reply, 1000)
  workspace.layout(workspace_beam.read(store, catalog())) |> expect.to_equal([])
  watershed_beam.is_synced(document) |> expect.to_be_true()
  watershed_beam.close(document)
}

@target(erlang)
pub fn ensure_times_out_on_missing_nested_channels_without_repair_test() -> Nil {
  let #(document, callbacks) = manual_document()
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
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          document,
          watershed_beam.root_typed(document),
          workspace_field(),
        ),
      )
    })
  process.receive(reply, 50) |> expect.to_equal(Error(Nil))
  let assert Ok(Error(workspace_beam.StorageError(_))) =
    process.receive(reply, 6000)
  watershed_beam.keys(watershed_beam.untyped(workspace_map(document)))
  |> expect.to_equal([])
  watershed_beam.is_synced(document) |> expect.to_be_true()
  watershed_beam.close(document)
}

@target(erlang)
pub fn ensure_rejects_a_foreign_root_before_waiting_test() -> Nil {
  let rig = start("workspace-beam-foreign-root")
  let author = connect(rig, "author")
  sluice.settle(rig)
  let assert Ok(_) = seed(rig, author)
  let peer = connect(rig, "reader")
  let before = watershed_beam.entries(watershed_beam.root(author))
  let reply = process.new_subject()
  let _worker =
    process.spawn(fn() {
      process.send(
        reply,
        workspace_beam.ensure(
          peer,
          watershed_beam.root_typed(author),
          workspace_field(),
        ),
      )
    })
  let assert Ok(Error(workspace_beam.StorageError(_))) =
    process.receive(reply, 100)
  watershed_beam.entries(watershed_beam.root(author)) |> expect.to_equal(before)
  watershed_beam.entries(watershed_beam.root(peer)) |> expect.to_equal([])
  watershed_beam.close(author)
  watershed_beam.close(peer)
}
