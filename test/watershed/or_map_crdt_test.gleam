import gleam/dynamic/decode
import gleam/json
import gleam/list
import test_support/expect
import watershed/channel
import watershed/crdt_core as core
import watershed/crdt_sim as sim
import watershed/crdt_wire
import watershed/or_map_kernel as kernel
import watershed/tree/checked_test as checked

fn document(replica: String) -> core.Document {
  let assert Ok(document) =
    core.new(core.config(
      room: "mv-or-map",
      compatibility: "mv-or-map/v1",
      replica: replica,
      session: replica <> "-session",
      root: channel.InitOrMap(kernel.MvRegisterMode),
    ))
  document
}

fn write(document: core.Document, key: String, value: String) -> core.Document {
  let assert Ok(#(document, _)) =
    core.edit(document, "root", channel.OrMapSetMvRegisterEdit(key, value))
  document
}

fn entries(document: core.Document) -> List(#(String, kernel.OrMapValue)) {
  let assert Ok(channel.OrMapState(state)) =
    core.channel_state(document, "root")
  kernel.entries(state)
}

fn projected_leaves(document: core.Document) -> List(#(String, String)) {
  let assert Ok([leaves]) =
    json.parse(
      checked.value(core.digest_canonical_json(document)),
      decode.at(
        ["channels"],
        decode.list(decode.at(
          ["state", "state", "entries"],
          decode.list({
            use key <- decode.field("key", decode.string)
            use leaf <- decode.field("value", decode.string)
            decode.success(#(key, leaf))
          }),
        )),
      ),
    )
  leaves
}

pub fn snapshot_import_restores_same_author_tally_in_new_channel_test() -> Nil {
  let assert Ok(#(source, created)) =
    core.create_channel(document("author"), channel.InitOrMap(kernel.TallyMode))
  let assert [descriptor] = created.created
  let assert Ok(#(source, _)) =
    core.edit(
      source,
      descriptor.address,
      channel.OrMapIncrementEdit("score", 5),
    )
  let assert Ok(#(loaded, _)) =
    core.import_snapshot(
      document("author"),
      checked.value(core.canonical_json(source)),
    )
  let assert Ok(#(loaded, _)) =
    core.edit(
      loaded,
      descriptor.address,
      channel.OrMapIncrementEdit("score", 1),
    )
  let assert Ok(channel.OrMapState(state)) =
    core.channel_state(loaded, descriptor.address)
  kernel.get(state, "score") |> expect.to_equal(Ok(kernel.Tally(6)))
}

pub fn snapshot_import_restores_register_clock_in_new_channel_test() -> Nil {
  let assert Ok(#(source, created)) =
    core.create_channel(
      document("author"),
      channel.InitOrMap(kernel.RegisterMode),
    )
  let assert [descriptor] = created.created
  let assert Ok(#(source, _)) =
    core.edit(
      source,
      descriptor.address,
      channel.OrMapSetRegisterEdit("title", "stored", 5000),
    )
  let assert Ok(#(loaded, _)) =
    core.import_snapshot(
      document("loader"),
      checked.value(core.canonical_json(source)),
    )
  let assert Ok(#(loaded, _)) =
    core.edit(
      loaded,
      descriptor.address,
      channel.OrMapSetRegisterEdit("title", "local", 1),
    )
  let assert Ok(channel.OrMapState(state)) =
    core.channel_state(loaded, descriptor.address)
  kernel.get(state, "title") |> expect.to_equal(Ok(kernel.Register("local")))
}

pub fn mv_or_map_digest_sorts_keys_nested_tags_and_vclocks_test() -> Nil {
  let a =
    document("a")
    |> write("z", "aaa")
    |> write("a", "zzz")
    |> write("gate", "open")
  let b = document("b") |> write("gate", "closed")
  let assert Ok(#(merged, _)) =
    core.receive(a, core.envelope(b, checked.value(core.state_message(b))))
  let leaves = projected_leaves(merged)
  list.map(leaves, fn(pair) { pair.0 }) |> expect.to_equal(["a", "gate", "z"])
  list.key_find(leaves, "gate")
  |> expect.to_equal(Ok(
    "{\"state\":{\"entries\":[{\"tag\":{\"c\":1,\"r\":\"a\"},\"value\":\"open\"},{\"tag\":{\"c\":1,\"r\":\"b\"},\"value\":\"closed\"}],\"vclock\":{\"a\":1,\"b\":1}},\"type\":\"mv_register\",\"v\":1}",
  ))
  let assert Ok(#(reverse, _)) =
    core.receive(b, core.envelope(a, checked.value(core.state_message(a))))
  checked.value(core.digest(reverse))
  |> expect.to_equal(checked.value(core.digest(merged)))
  let assert Ok(#(imported, _)) =
    core.import_snapshot(
      document("loader"),
      checked.value(core.canonical_json(merged)),
    )
  checked.value(core.digest(imported))
  |> expect.to_equal(checked.value(core.digest(merged)))
}

pub fn mv_or_map_mesh_reorder_duplicate_late_join_and_reconnect_test() -> Nil {
  let mesh =
    sim.new()
    |> sim.add("a", document("a"))
    |> sim.add("b", document("b"))
    |> sim.connect("a", "b")
    |> sim.settle
    |> sim.edit("a", "root", channel.OrMapSetMvRegisterEdit("gate", "open"))
    |> sim.edit("b", "root", channel.OrMapSetMvRegisterEdit("gate", "closed"))
  let #(mesh, packets) = sim.take_queue(mesh)
  let mesh =
    mesh
    |> sim.enqueue(list.append(list.reverse(packets), packets))
    |> sim.settle
    |> sim.add("late", document("late"))
    |> sim.connect("b", "late")
    |> sim.settle
    |> sim.gossip_state
  list.each(["a", "b", "late"], fn(name) {
    entries(sim.document(mesh, name))
    |> expect.to_equal([#("gate", kernel.MvRegister(["closed", "open"]))])
    checked.value(core.digest(sim.document(mesh, name)))
    |> expect.to_equal(checked.value(core.digest(sim.document(mesh, "a"))))
  })
  let mesh =
    mesh
    |> sim.disconnect("a", "b")
    |> sim.edit("a", "root", channel.OrMapSetMvRegisterEdit("gate", "resolved"))
    |> sim.connect("a", "b")
    |> sim.settle
    |> sim.gossip_state
    |> sim.gossip_state
    |> sim.enqueue(packets)
    |> sim.settle
  list.each(["a", "b", "late"], fn(name) {
    entries(sim.document(mesh, name))
    |> expect.to_equal([#("gate", kernel.MvRegister(["resolved"]))])
    checked.value(core.digest(sim.document(mesh, name)))
    |> expect.to_equal(checked.value(core.digest(sim.document(mesh, "a"))))
  })
}

pub fn mv_or_map_digest_retains_resolution_and_removed_leaf_history_test() -> Nil {
  let a = document("a") |> write("gate", "same")
  let b = document("b") |> write("gate", "same")
  let assert Ok(#(both, _)) =
    core.receive(a, core.envelope(b, checked.value(core.state_message(b))))
  entries(both)
  |> expect.to_equal([#("gate", kernel.MvRegister(["same", "same"]))])
  let resolved = write(both, "gate", "same")
  entries(resolved) |> expect.to_equal(entries(a))
  checked.value(core.digest(resolved))
  |> expect.to_not_equal(checked.value(core.digest(a)))
  checked.value(core.digest(resolved))
  |> expect.to_not_equal(checked.value(core.digest(both)))
  let assert Ok(#(removed, _)) =
    core.edit(resolved, "root", channel.OrMapRemoveEdit("gate"))
  entries(removed) |> expect.to_equal([])
  projected_leaves(removed) |> expect.to_equal(projected_leaves(resolved))
  checked.value(core.digest(removed))
  |> expect.to_not_equal(checked.value(core.digest(document("a"))))
  let assert Ok(#(loaded, _)) =
    core.import_snapshot(
      document("new"),
      checked.value(core.canonical_json(removed)),
    )
  let assert Ok(#(loaded, _)) =
    core.receive(loaded, core.envelope(b, checked.value(core.state_message(b))))
  entries(loaded) |> expect.to_equal([])
  let loaded = write(loaded, "gate", "restored")
  entries(loaded)
  |> expect.to_equal([#("gate", kernel.MvRegister(["restored"]))])
}

pub fn mv_or_map_replaying_delta_under_new_message_id_is_idempotent_test() -> Nil {
  let assert Ok(#(a, outcome)) =
    core.edit(
      document("a"),
      "root",
      channel.OrMapSetMvRegisterEdit("gate", "open"),
    )
  let assert [crdt_wire.Delta(id, address, kind, operation)] = outcome.broadcast
  let b = document("b")
  let original = crdt_wire.Delta(id, address, kind, operation)
  let assert Ok(#(b, _)) = core.receive(b, core.envelope(a, original))
  let duplicate =
    crdt_wire.Delta(
      crdt_wire.MessageId(id.replica, id.counter + 1),
      address,
      kind,
      operation,
    )
  let assert Ok(#(b, result)) = core.receive(b, core.envelope(a, duplicate))
  result.events |> expect.to_equal([])
  entries(b) |> expect.to_equal([#("gate", kernel.MvRegister(["open"]))])
  checked.value(core.digest(b))
  |> expect.to_equal(checked.value(core.digest(a)))
}
