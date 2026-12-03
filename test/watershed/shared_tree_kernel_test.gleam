import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect
import watershed/fluid_ids
import watershed/tree/change
import watershed/tree/forest
import watershed/tree/history
import watershed/tree/runtime as tree_runtime
import watershed/tree/schema
import watershed/tree/shared_change
import watershed/tree/types.{
  type TreeError, ArrayValue, AtomId, ClearField, DefaultCommit, InvalidEdit,
  MapSet, MapValue, NumberValue, ObjectValue, SetField, StringValue, UndoCommit,
}
import watershed/tree_kernel

const tree_schema =
  "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"Point\":{\"kind\":{\"object\":{\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}},\"Root\":{\"kind\":{\"object\":{\"point\":{\"kind\":\"Value\",\"types\":[\"Point\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"

const optional_schema =
  "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},\"Point\":{\"kind\":{\"object\":{\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}},\"Root\":{\"kind\":{\"object\":{\"point\":{\"kind\":\"Value\",\"types\":[\"Point\"]},\"note\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"

const score_schema =
  "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"Point\":{\"kind\":{\"object\":{\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}},\"Root\":{\"kind\":{\"object\":{\"point\":{\"kind\":\"Value\",\"types\":[\"Point\"]},\"score\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.number\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"

const optional_score_schema =
  "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},\"Point\":{\"kind\":{\"object\":{\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}},\"Root\":{\"kind\":{\"object\":{\"point\":{\"kind\":\"Value\",\"types\":[\"Point\"]},\"note\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]},\"score\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.number\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"

const forest_schema =
  "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},\"Items\":{\"kind\":{\"object\":{\"\":{\"kind\":\"Sequence\",\"types\":[\"com.fluidframework.leaf.string\"]}}}},\"NamedMap\":{\"kind\":{\"map\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}},\"Root\":{\"kind\":{\"object\":{\"title\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.string\"]},\"items\":{\"kind\":\"Value\",\"types\":[\"NamedMap\"]},\"list\":{\"kind\":\"Value\",\"types\":[\"Items\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"

fn session() -> fluid_ids.SessionId {
  let assert Ok(id) =
    fluid_ids.session_id("00000000-0000-4000-8000-000000000001")
  id
}

fn view_id() -> fluid_ids.StableId {
  let assert Ok(id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000002")
  id
}

fn revision() -> fluid_ids.StableId {
  let assert Ok(id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000003")
  id
}

fn other_session() -> fluid_ids.SessionId {
  let assert Ok(id) =
    fluid_ids.session_id("00000000-0000-4000-8000-000000000004")
  id
}

fn other_revision() -> fluid_ids.StableId {
  let assert Ok(id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000005")
  id
}

fn third_revision() -> fluid_ids.StableId {
  let assert Ok(id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000006")
  id
}

fn root() -> types.TreeValue {
  ObjectValue("Root", [
    #("point", ObjectValue("Point", [#("x", NumberValue(1.0))])),
  ])
}

fn initial_state() -> tree_kernel.TreeState {
  initial_state_for(session())
}

fn initial_state_for(local: fluid_ids.SessionId) -> tree_kernel.TreeState {
  let assert Ok(stored) = schema.stored_from_string(tree_schema)
  let assert Ok(view) = schema.view_from_string(tree_schema)
  let initial = history.inspect(history.new(local)).sequenced
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root()), [], 0),
      initial,
    )
  let assert Ok(state) = tree_kernel.restore(snapshot, view_id(), local, view)
  state
}

fn forest_state() -> tree_kernel.TreeState {
  let assert Ok(stored) = schema.stored_from_string(forest_schema)
  let assert Ok(view) = schema.view_from_string(forest_schema)
  let initial = history.inspect(history.new(session())).sequenced
  let root =
    ObjectValue("Root", [
      #("title", StringValue("base")),
      #("items", MapValue("NamedMap", [#("seed", StringValue("value"))])),
      #("list", ArrayValue("Items", [StringValue("a"), StringValue("b")])),
    ])
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root), [], 0),
      initial,
    )
  let assert Ok(state) =
    tree_kernel.restore(snapshot, view_id(), session(), view)
  state
}

fn no_mint(
  _state: Nil,
) -> Result(#(fluid_ids.StableId, change.IdentityOrder, Nil), TreeError) {
  Error(types.InvalidHistory("unexpected rollback allocation"))
}

type Allocation {
  Allocation(
    revisions: List(fluid_ids.StableId),
    order: change.IdentityOrder,
    consumed: Int,
  )
}

fn mint(
  allocation: Allocation,
) -> Result(#(fluid_ids.StableId, change.IdentityOrder, Allocation), TreeError) {
  case allocation.revisions {
    [] -> Error(types.InvalidHistory("rollback allocation is exhausted"))
    [revision, ..rest] ->
      Ok(#(
        revision,
        allocation.order,
        Allocation(rest, allocation.order, allocation.consumed + 1),
      ))
  }
}

pub fn shared_tree_kernel_restores_checked_snapshot_test() {
  let assert Ok(stored) = schema.stored_from_string(tree_schema)
  let assert Ok(view) = schema.view_from_string(tree_schema)
  let initial = history.inspect(history.new(session())).sequenced
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root()), [], 0),
      initial,
    )
  let assert Ok(state) =
    tree_kernel.restore(snapshot, view_id(), session(), view)
  tree_kernel.read(state, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
  tree_kernel.snapshot(state) |> expect.to_equal(Ok(snapshot))
}

pub fn shared_tree_kernel_rejects_incompatible_view_test() {
  let assert Ok(stored) = schema.stored_from_string(tree_schema)
  let assert Ok(view) =
    schema.view_from_string(string.replace(
      tree_schema,
      "\"Value\"",
      "\"Optional\"",
    ))
  let initial = history.inspect(history.new(session())).sequenced
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root()), [], 0),
      initial,
    )
  tree_kernel.restore(snapshot, view_id(), session(), view)
  |> expect.to_be_error
  Nil
}

pub fn shared_tree_kernel_restores_supported_snapshot_without_view_test() {
  let assert Ok(stored) = schema.stored_from_string(tree_schema)
  let initial = history.inspect(history.new(session())).sequenced
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root()), [], 0),
      initial,
    )
  let assert Ok(state) =
    tree_kernel.restore_unviewed(snapshot, view_id(), session())
  tree_kernel.read(state, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
}

pub fn shared_tree_kernel_rejects_corrupt_forest_test() {
  let assert Ok(stored) = schema.stored_from_string(tree_schema)
  let initial = history.inspect(history.new(session())).sequenced
  tree_kernel.snapshot_from_parts(
    view_id(),
    stored,
    forest.ForestData(None, [], 0),
    initial,
  )
  |> expect.to_be_error
  Nil
}

pub fn shared_tree_kernel_edits_locally_without_snapshotting_pending_test() {
  let state = initial_state()
  let assert Ok(before) = tree_kernel.snapshot(state)
  let assert Ok(order) = change.identity_order([#(revision(), -1)])
  let assert Ok(#(edited, commit, events)) =
    tree_kernel.apply_local(
      state,
      revision(),
      order,
      SetField(["point", "x"], NumberValue(7.0)),
    )
  commit.revision |> expect.to_equal(revision())
  events.events |> expect.to_equal([tree_kernel.TreeChanged(True)])
  tree_kernel.read(edited, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(7.0))))
  let assert Ok(visible_data) = tree_kernel.visible_data(edited)
  visible_data.root |> expect.to_not_equal(Some(root()))
  list.length(visible_data.detached) |> expect.to_equal(1)
  tree_kernel.history_view(edited).pending
  |> expect.to_equal([commit])
  tree_kernel.snapshot(edited) |> expect.to_equal(Ok(before))
  let assert Ok(#(acked, events, Nil)) =
    tree_kernel.receive(
      edited,
      commit,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  events.events |> expect.to_equal([])
  let assert Ok(after) = tree_kernel.snapshot(acked)
  after |> expect.to_not_equal(before)
  let #(_, sequenced_data, sequenced_history) =
    tree_kernel.snapshot_parts(after)
  sequenced_data.root
  |> expect.to_equal(
    Some(
      ObjectValue("Root", [
        #("point", ObjectValue("Point", [#("x", NumberValue(7.0))])),
      ]),
    ),
  )
  list.length(sequenced_history.trunk) |> expect.to_equal(1)
  let assert Ok(view) = schema.view_from_string(tree_schema)
  let assert Ok(reloaded) =
    tree_kernel.restore(after, view_id(), session(), view)
  tree_kernel.read(reloaded, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(7.0))))
}

pub fn shared_tree_kernel_preview_edits_without_pending_history_test() {
  let state = initial_state()
  let compressor = fluid_ids.new(session())
  let assert Ok(Some(authored)) =
    tree_runtime.author_edit_change(
      state,
      SetField(["point", "x"], NumberValue(7.0)),
      compressor,
    )
  tree_kernel.read(authored.state, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(7.0))))
  tree_kernel.history_view(authored.state).pending |> expect.to_equal([])
  authored.events.events |> expect.to_equal([tree_kernel.TreeChanged(True)])

  let assert Ok(#(ordinary, Some(commit), events, ordinary_compressor)) =
    tree_runtime.author_edit(
      state,
      SetField(["point", "x"], NumberValue(7.0)),
      compressor,
    )
  tree_kernel.history_view(ordinary).pending |> expect.to_equal([commit])
  events |> expect.to_equal(authored.events)
  ordinary_compressor |> expect.to_equal(authored.compressor)
}

pub fn shared_tree_kernel_rejects_invalid_edit_before_allocation_test() {
  let state = initial_state()
  let assert Ok(before) = tree_kernel.snapshot(state)
  let assert Error(InvalidEdit(_, _)) =
    tree_kernel.validate_edit(state, ClearField(["point", "x"]))
  tree_kernel.validate_edit(
    state,
    SetField(["point", "x"], StringValue("wrong type")),
  )
  |> expect.to_be_error
  let assert Ok(order) = change.identity_order([#(revision(), -1)])
  tree_kernel.apply_local(state, revision(), order, ClearField(["point", "x"]))
  |> expect.to_be_error
  tree_kernel.snapshot(state) |> expect.to_equal(Ok(before))
  tree_kernel.read(state, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
}

pub fn shared_tree_kernel_suppresses_same_value_event_test() {
  let state = initial_state()
  let assert Ok(order) = change.identity_order([#(revision(), -1)])
  let assert Ok(#(edited, _, events)) =
    tree_kernel.apply_local(
      state,
      revision(),
      order,
      SetField(["point", "x"], NumberValue(1.0)),
    )
  events.events |> expect.to_equal([])
  tree_kernel.read(edited, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
}

pub fn shared_tree_kernel_revert_preserves_unrelated_forest_content_and_handle_test() {
  let assert Ok(order) =
    change.identity_order([
      #(revision(), -3),
      #(other_revision(), -2),
      #(third_revision(), -1),
    ])
  let assert Ok(#(edited, target, _)) =
    tree_kernel.apply_local(
      forest_state(),
      revision(),
      order,
      SetField(["title"], StringValue("changed")),
    )
  let assert Ok(#(retained, id)) =
    tree_kernel.retain_revertible(edited, target.revision, DefaultCommit)
  let assert Ok(#(advanced, _, _)) =
    tree_kernel.apply_local(
      retained,
      other_revision(),
      order,
      MapSet(["items"], "later", StringValue("kept")),
    )
  let assert Ok(#(reverted, inverse, UndoCommit, events)) =
    tree_kernel.revert(advanced, id, third_revision(), order)

  inverse.revision |> expect.to_equal(third_revision())
  events.events |> expect.to_equal([tree_kernel.TreeChanged(True)])
  tree_kernel.read(reverted, ["title"])
  |> expect.to_equal(Ok(Some(StringValue("base"))))
  tree_kernel.map_entries(reverted, ["items"])
  |> expect.to_equal(
    Ok([
      #("later", StringValue("kept")),
      #("seed", StringValue("value")),
    ]),
  )
  tree_kernel.array_values(reverted, ["list"])
  |> expect.to_equal(Ok([StringValue("a"), StringValue("b")]))
  tree_kernel.revertible_is_valid(reverted, id) |> expect.to_equal(True)
  tree_kernel.history_view(reverted).pending
  |> list.length
  |> expect.to_equal(3)
}

pub fn shared_tree_kernel_receive_remote_and_duplicate_test() {
  let sender = initial_state_for(other_session())
  let receiver = initial_state()
  let assert Ok(order) = change.identity_order([#(other_revision(), -1)])
  let assert Ok(#(_, commit, _)) =
    tree_kernel.apply_local(
      sender,
      other_revision(),
      order,
      SetField(["point", "x"], NumberValue(9.0)),
    )
  let assert Ok(#(updated, events, Nil)) =
    tree_kernel.receive(
      receiver,
      commit,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  events.events |> expect.to_equal([tree_kernel.TreeChanged(False)])
  tree_kernel.read(updated, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(9.0))))
  let assert Ok(#(replayed, events, Nil)) =
    tree_kernel.receive(
      updated,
      commit,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  events.events |> expect.to_equal([])
  tree_kernel.snapshot(replayed)
  |> expect.to_equal(tree_kernel.snapshot(updated))
}

pub fn shared_tree_kernel_rebases_pending_and_snapshots_trunk_test() {
  let local = initial_state()
  let peer = initial_state_for(other_session())
  let assert Ok(rollback) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000006")
  let assert Ok(authored_order) =
    change.identity_order([
      #(revision(), -2),
      #(other_revision(), -1),
    ])
  let assert Ok(rollback_order) =
    change.identity_order([
      #(revision(), -2),
      #(other_revision(), -1),
      #(rollback, 0),
    ])
  let assert Ok(#(local, _, _)) =
    tree_kernel.apply_local(
      local,
      revision(),
      authored_order,
      SetField(["point", "x"], NumberValue(7.0)),
    )
  let assert Ok(#(_, remote, _)) =
    tree_kernel.apply_local(
      peer,
      other_revision(),
      authored_order,
      SetField(["point", "x"], NumberValue(8.0)),
    )
  let assert Ok(#(received, _, allocation)) =
    tree_kernel.receive(
      local,
      remote,
      types.SequencePoint(1, 0),
      0,
      0,
      Allocation([rollback], rollback_order, 0),
      mint,
    )
  allocation.consumed |> expect.to_equal(1)
  let assert Ok(snapshot) = tree_kernel.snapshot(received)
  let assert Ok(view) = schema.view_from_string(tree_schema)
  let assert Ok(reloaded) =
    tree_kernel.restore(snapshot, view_id(), other_session(), view)
  tree_kernel.read(reloaded, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(8.0))))
}

pub fn shared_tree_kernel_rebinds_authored_orders_before_remote_delivery_test() {
  let local = initial_state()
  let peer = initial_state_for(other_session())
  let assert Ok(rollback) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000006")
  let assert Ok(local_order) = change.identity_order([#(revision(), -1)])
  let assert Ok(peer_order) = change.identity_order([#(other_revision(), -1)])
  let assert Ok(delivery_order) =
    change.identity_order([
      #(revision(), 513),
      #(other_revision(), 1),
      #(rollback, 1025),
    ])
  let assert Ok(#(local, _, _)) =
    tree_kernel.apply_local(
      local,
      revision(),
      local_order,
      SetField(["point", "x"], NumberValue(7.0)),
    )
  let assert Ok(#(_, remote, _)) =
    tree_kernel.apply_local(
      peer,
      other_revision(),
      peer_order,
      SetField(["point", "x"], NumberValue(8.0)),
    )
  let assert Ok(before) = tree_kernel.snapshot(local)
  tree_kernel.receive_ordered(
    local,
    remote,
    peer_order,
    types.SequencePoint(1, 0),
    0,
    0,
    Nil,
    no_mint,
  )
  |> expect.to_be_error
  tree_kernel.snapshot(local) |> expect.to_equal(Ok(before))
  let #(received, _, _) = case
    tree_kernel.receive_ordered(
      local,
      remote,
      delivery_order,
      types.SequencePoint(1, 0),
      0,
      0,
      Allocation([rollback], delivery_order, 0),
      mint,
    )
  {
    Ok(value) -> value
    Error(error) -> panic as string.inspect(error)
  }

  tree_kernel.read(received, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(7.0))))
  tree_kernel.history_view(received).pending
  |> list.length
  |> expect.to_equal(1)
  list.any(tree_kernel.identity_revisions(received), fn(id) { id == rollback })
  |> expect.to_equal(False)
}

pub fn shared_tree_kernel_advances_non_tree_messages_before_first_commit_test() {
  let initial = initial_state()
  let peer = initial_state_for(other_session())
  let assert Ok(order) = change.identity_order([#(other_revision(), -1)])
  let assert Ok(#(_, commit, _)) =
    tree_kernel.apply_local(
      peer,
      other_revision(),
      order,
      SetField(["point", "x"], NumberValue(3.0)),
    )
  let assert Ok(#(after_one, Nil)) =
    tree_kernel.advance_document(initial, 1, 0, Nil, no_mint)
  let assert Ok(#(after_two, Nil)) =
    tree_kernel.advance_document(after_one, 2, 0, Nil, no_mint)
  tree_kernel.read(after_two, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
  tree_kernel.history_view(after_two).sequenced.trunk
  |> expect.to_equal([])
  let assert Ok(#(received, events, Nil)) =
    tree_kernel.receive_ordered(
      after_two,
      commit,
      order,
      types.SequencePoint(3, 0),
      2,
      0,
      Nil,
      no_mint,
    )
  events.events |> expect.to_equal([tree_kernel.TreeChanged(False)])
  tree_kernel.read(received, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(3.0))))
}

pub fn shared_tree_kernel_rebinding_drops_unused_identity_keys_test() {
  let assert Ok(order) =
    change.identity_order([#(revision(), 1), #(other_revision(), 513)])
  let assert Ok(bound) =
    change.rebind_identity_order(change.empty(), order, [revision()])
  change.identity_revisions(bound) |> expect.to_equal([revision()])
}

pub fn shared_tree_kernel_rebinding_trims_obsolete_history_keys_test() {
  let assert Ok(third) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000006")
  let revisions = [revision(), other_revision(), third]
  let assert Ok(order) =
    change.identity_order([
      #(revision(), 1),
      #(other_revision(), 513),
      #(third, 1025),
    ])
  let _ =
    list.fold(revisions, #(history.new(session()), 0), fn(state, revision) {
      let sequence = state.1 + 1
      let commit =
        history.Commit(
          revision,
          session(),
          shared_change.from_data(change.empty()),
        )
      let assert Ok(appended) = history.append_local(state.0, commit)
      let assert Ok(bound) =
        history.rebind_identity_order(appended.history, order)
      let assert Ok(#(update, Nil)) =
        history.receive(
          bound,
          commit,
          types.SequencePoint(sequence, 0),
          sequence - 1,
          sequence,
          Nil,
          no_mint,
        )
      history.identity_revisions(update.history) |> expect.to_equal([])
      #(update.history, sequence)
    })
  Nil
}

pub fn shared_tree_kernel_failed_receive_preserves_both_views_test() {
  let state = initial_state()
  let peer = initial_state_for(other_session())
  let assert Ok(order) = change.identity_order([#(other_revision(), -1)])
  let assert Ok(#(_, commit, _)) =
    tree_kernel.apply_local(
      peer,
      other_revision(),
      order,
      SetField(["point", "x"], NumberValue(9.0)),
    )
  let assert Ok(before) = tree_kernel.snapshot(state)
  tree_kernel.receive(
    state,
    commit,
    types.SequencePoint(1, 0),
    2,
    0,
    Nil,
    no_mint,
  )
  |> expect.to_be_error
  tree_kernel.snapshot(state) |> expect.to_equal(Ok(before))
  tree_kernel.read(state, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
}

pub fn shared_tree_kernel_optional_set_clear_preserves_absence_test() {
  let assert Ok(stored) = schema.stored_from_string(optional_schema)
  let assert Ok(view) = schema.view_from_string(optional_schema)
  let initial = history.inspect(history.new(session())).sequenced
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root()), [], 0),
      initial,
    )
  let assert Ok(state) =
    tree_kernel.restore(snapshot, view_id(), session(), view)
  tree_kernel.read(state, ["note"]) |> expect.to_equal(Ok(None))
  let assert Ok(order) =
    change.identity_order([
      #(revision(), -2),
      #(other_revision(), -1),
    ])
  let assert Ok(#(set, _, _)) =
    tree_kernel.apply_local(
      state,
      revision(),
      order,
      SetField(["note"], StringValue("present")),
    )
  tree_kernel.read(set, ["note"])
  |> expect.to_equal(Ok(Some(StringValue("present"))))
  let assert Ok(#(cleared, _, _)) =
    tree_kernel.apply_local(set, other_revision(), order, ClearField(["note"]))
  tree_kernel.read(cleared, ["note"]) |> expect.to_equal(Ok(None))
}

pub fn shared_tree_kernel_local_ids_continue_after_ack_test() {
  let assert Ok(stored) = schema.stored_from_string(optional_schema)
  let assert Ok(view) = schema.view_from_string(optional_schema)
  let initial = history.inspect(history.new(session())).sequenced
  let assert Ok(snapshot) =
    tree_kernel.snapshot_from_parts(
      view_id(),
      stored,
      forest.ForestData(Some(root()), [], 0),
      initial,
    )
  let assert Ok(state) =
    tree_kernel.restore(snapshot, view_id(), session(), view)
  let assert Ok(order) =
    change.identity_order([#(revision(), -2), #(other_revision(), -1)])
  let assert Ok(#(set, commit, _)) =
    tree_kernel.apply_local(
      state,
      revision(),
      order,
      SetField(["note"], StringValue("present")),
    )
  let assert Ok(#(acked, _, Nil)) =
    tree_kernel.receive(
      set,
      commit,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  let assert Ok(#(cleared, _, _)) =
    tree_kernel.apply_local(
      acked,
      other_revision(),
      order,
      ClearField(["note"]),
    )
  let assert Ok(data) = tree_kernel.visible_data(cleared)
  let assert [detached] = data.detached
  detached.id |> expect.to_equal(AtomId(Some(other_revision()), 3))
}

pub fn shared_tree_kernel_pending_schema_is_not_snapshotted_test() {
  let state = initial_state()
  let assert Ok(before) = schema.stored_from_string(tree_schema)
  let assert Ok(after) = schema.stored_from_string(score_schema)
  let assert Ok(change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(before),
        schema.FixedSchema(after),
        False,
      ),
    ])
  let assert Ok(order) = change.identity_order([#(revision(), -1)])
  let assert Ok(#(updated, _, events)) =
    tree_kernel.apply_local_change(state, revision(), order, change)

  schema.stored_to_json(tree_kernel.stored_schema(updated))
  |> expect.to_equal(schema.stored_to_json(after))
  events.events |> expect.to_equal([tree_kernel.SchemaChanged(True)])

  let assert Ok(snapshot) = tree_kernel.snapshot(updated)
  let #(snapshotted, _, _) = tree_kernel.snapshot_parts(snapshot)
  schema.stored_to_json(snapshotted)
  |> expect.to_equal(schema.stored_to_json(before))
}

pub fn shared_tree_kernel_replayed_schema_keeps_pending_schema_test() {
  let state = initial_state()
  let assert Ok(base) = schema.stored_from_string(tree_schema)
  let assert Ok(optional) = schema.stored_from_string(optional_schema)
  let assert Ok(optional_score) =
    schema.stored_from_string(optional_score_schema)
  let assert Ok(first_change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(base),
        schema.FixedSchema(optional),
        False,
      ),
    ])
  let assert Ok(first_order) = change.identity_order([#(revision(), -1)])
  let assert Ok(#(pending, first, _)) =
    tree_kernel.apply_local_change(state, revision(), first_order, first_change)
  let assert Ok(#(acked, _, Nil)) =
    tree_kernel.receive(
      pending,
      first,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  let assert Ok(second_change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(optional),
        schema.FixedSchema(optional_score),
        False,
      ),
    ])
  let assert Ok(second_order) =
    change.identity_order([
      #(revision(), -2),
      #(other_revision(), -1),
    ])
  let assert Ok(#(pending, second, _)) =
    tree_kernel.apply_local_change(
      acked,
      other_revision(),
      second_order,
      second_change,
    )

  let assert Ok(#(replayed, events, Nil)) =
    tree_kernel.receive(
      pending,
      first,
      types.SequencePoint(2, 0),
      0,
      0,
      Nil,
      no_mint,
    )

  events.events |> expect.to_equal([])
  tree_kernel.stored_schema(replayed) |> expect.to_equal(optional_score)
  tree_kernel.history_view(replayed).pending |> expect.to_equal([second])
}

pub fn shared_tree_kernel_replayed_schema_after_empty_keeps_pending_schema_test() {
  let state = initial_state()
  let assert Ok(base) = schema.stored_from_string(tree_schema)
  let assert Ok(optional) = schema.stored_from_string(optional_schema)
  let assert Ok(optional_score) =
    schema.stored_from_string(optional_score_schema)
  let assert Ok(first_change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(base),
        schema.FixedSchema(optional),
        False,
      ),
    ])
  let assert Ok(first_order) = change.identity_order([#(revision(), -1)])
  let assert Ok(#(pending, first, _)) =
    tree_kernel.apply_local_change(state, revision(), first_order, first_change)
  let assert Ok(#(acked, _, Nil)) =
    tree_kernel.receive(
      pending,
      first,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  let empty =
    history.Commit(third_revision(), other_session(), shared_change.empty())
  let assert Ok(#(advanced, _, Nil)) =
    tree_kernel.receive(
      acked,
      empty,
      types.SequencePoint(2, 0),
      1,
      0,
      Nil,
      no_mint,
    )
  let assert Ok(second_change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(optional),
        schema.FixedSchema(optional_score),
        False,
      ),
    ])
  let assert Ok(second_order) =
    change.identity_order([
      #(revision(), -3),
      #(other_revision(), -2),
      #(third_revision(), -1),
    ])
  let assert Ok(#(pending, second, _)) =
    tree_kernel.apply_local_change(
      advanced,
      other_revision(),
      second_order,
      second_change,
    )

  let assert Ok(#(replayed, events, Nil)) =
    tree_kernel.receive(
      pending,
      first,
      types.SequencePoint(3, 0),
      2,
      0,
      Nil,
      no_mint,
    )

  events.events |> expect.to_equal([])
  tree_kernel.stored_schema(replayed) |> expect.to_equal(optional_score)
  tree_kernel.history_view(replayed).pending |> expect.to_equal([second])
}

pub fn shared_tree_kernel_replayed_schema_keeps_advanced_visible_and_snapshot_test() {
  let state = initial_state()
  let assert Ok(base) = schema.stored_from_string(tree_schema)
  let assert Ok(optional) = schema.stored_from_string(optional_schema)
  let assert Ok(optional_score) =
    schema.stored_from_string(optional_score_schema)
  let assert Ok(first_change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(base),
        schema.FixedSchema(optional),
        False,
      ),
    ])
  let assert Ok(order) =
    change.identity_order([
      #(revision(), -2),
      #(other_revision(), -1),
    ])
  let assert Ok(#(pending, first, _)) =
    tree_kernel.apply_local_change(state, revision(), order, first_change)
  let assert Ok(#(acked, _, Nil)) =
    tree_kernel.receive(
      pending,
      first,
      types.SequencePoint(1, 0),
      0,
      0,
      Nil,
      no_mint,
    )
  let assert Ok(second_change) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(optional),
        schema.FixedSchema(optional_score),
        False,
      ),
    ])
  let assert Ok(#(pending, second, _)) =
    tree_kernel.apply_local_change(
      acked,
      other_revision(),
      order,
      second_change,
    )
  let assert Ok(#(advanced, _, Nil)) =
    tree_kernel.receive(
      pending,
      second,
      types.SequencePoint(2, 0),
      1,
      0,
      Nil,
      no_mint,
    )

  let assert Ok(#(replayed, events, Nil)) =
    tree_kernel.receive(
      advanced,
      first,
      types.SequencePoint(3, 0),
      2,
      0,
      Nil,
      no_mint,
    )

  events.events |> expect.to_equal([])
  tree_kernel.stored_schema(replayed) |> expect.to_equal(optional_score)
  let assert Ok(snapshot) = tree_kernel.snapshot(replayed)
  let #(snapshotted, _, _) = tree_kernel.snapshot_parts(snapshot)
  snapshotted |> expect.to_equal(optional_score)
}

pub fn shared_tree_kernel_rejects_invalid_schema_change_atomically_test() {
  let state = initial_state()
  let assert Ok(before) = schema.stored_from_string(tree_schema)
  let assert Ok(after) = schema.stored_from_string(score_schema)
  let assert Ok(invalid) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(after),
        schema.FixedSchema(before),
        False,
      ),
    ])
  let assert Ok(order) = change.identity_order([#(revision(), -1)])
  let assert Ok(snapshot) = tree_kernel.snapshot(state)

  tree_kernel.apply_local_change(state, revision(), order, invalid)
  |> expect.to_be_error
  tree_kernel.snapshot(state) |> expect.to_equal(Ok(snapshot))
  tree_kernel.history_view(state).pending |> expect.to_equal([])
  tree_kernel.stored_schema(state) |> expect.to_equal(before)
}

pub fn shared_tree_kernel_orders_schema_before_tree_events_test() {
  let state = initial_state()
  let assert Ok(before) = schema.stored_from_string(tree_schema)
  let assert Ok(after) = schema.stored_from_string(score_schema)
  let assert Ok(authoring_forest) = forest.new(view_id(), after, Some(root()))
  let assert Ok(order) = change.identity_order([#(revision(), -1)])
  let assert Ok(data) =
    change.edit_from(
      after,
      authoring_forest,
      revision(),
      SetField(["score"], NumberValue(7.0)),
      order,
      0,
    )
  let assert Ok(outer) =
    shared_change.from_changes([
      shared_change.SchemaChange(
        schema.FixedSchema(before),
        schema.FixedSchema(after),
        False,
      ),
      shared_change.DataChange(data),
    ])
  let assert Ok(#(updated, _, events)) =
    tree_kernel.apply_local_change(state, revision(), order, outer)

  events.events
  |> expect.to_equal([
    tree_kernel.SchemaChanged(True),
    tree_kernel.TreeChanged(True),
  ])
  tree_kernel.read(updated, ["score"])
  |> expect.to_equal(Ok(Some(NumberValue(7.0))))
}
