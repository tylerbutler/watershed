import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import spillway/types
import test_support/expect
import watershed/canonical_json
import watershed/channel
import watershed/client_id
import watershed/container

import watershed/directory_kernel
import watershed/fluid_ids
import watershed/handle
import watershed/json_ot
import watershed/map_kernel
import watershed/runtime_core
import watershed/tree/change as tree_change
import watershed/tree/codec
import watershed/tree/codec/summary as tree_summary_codec
import watershed/tree/fixtures
import watershed/tree/identifier_fixture
import watershed/tree/runtime as tree_runtime
import watershed/tree/runtime_fixture
import watershed/tree/schema as tree_schema
import watershed/tree/shared_change
import watershed/tree/summary as tree_summary
import watershed/tree/types as tree_types
import watershed/tree_kernel
import watershed/wire
import watershed/wire/fluid_container
import watershed/wire/fluid_document
import watershed/wire/op as wire_op
import watershed/wire/socket

const peer_session = "30000000-0000-4000-8000-000000000003"

fn map_core_for(client_id: String, session_id: String) -> runtime_core.Core {
  map_core_for_root(
    client_id,
    session_id,
    tree_types.ObjectValue("org.watershed.shared-tree.m2.Root", [
      #(
        "items",
        tree_types.MapValue("org.watershed.shared-tree.m2.DynamicMap", []),
      ),
    ]),
  )
}

fn map_core_for_root(
  client_id: String,
  session_id: String,
  root: tree_types.TreeValue,
) -> runtime_core.Core {
  let input =
    runtime_fixture.routed_map_seed_input("objectContainedMap", root)
    |> expect.to_be_ok()
  let assert Some(compressor) = input.compressor
  let assert Ok(serialized) = fluid_ids.serialize(compressor, False)
  let assert Ok(session) = fluid_ids.session_id(session_id)
  let compressor =
    fluid_ids.deserialize(serialized, session) |> expect.to_be_ok()
  let seed =
    runtime_core.bootstrap_seed(
      runtime_core.BootstrapSeedInput(..input, compressor: Some(compressor)),
    )
    |> expect.to_be_ok()
  let assert runtime_core.Complete(core) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected(client_id, [], 0),
      seed,
    )
    |> expect.to_be_ok()
  core
}

fn map_core() -> runtime_core.Core {
  map_core_for("reader", peer_session)
}

fn map_message(
  sender: runtime_core.Core,
  outbound: wire.OutboundOperation,
  sequence: Int,
) -> types.SequencedDocumentMessage(dynamic.Dynamic) {
  types.SequencedDocumentMessage(
    ..from_outbound(outbound),
    client_id: Some(sender.client_id),
    sequence_number: sequence,
  )
}

fn applied_revision(
  events: List(#(String, channel.ChannelEvent)),
) -> fluid_ids.StableId {
  events
  |> list.find_map(fn(event) {
    case event.1 {
      channel.TreeCommitApplied(revision, _, _, _) -> Ok(revision)
      _ -> Error(Nil)
    }
  })
  |> expect.to_be_ok
}

fn allocation_count(batch: fluid_container.DecodedBatch) -> Int {
  list.fold(batch.messages, 0, fn(total, message) {
    case message.kind {
      fluid_container.IdAllocation(fluid_ids.CreationRange(ids: Some(ids), ..)) ->
        total + ids.count
      _ -> total
    }
  })
}

fn upgraded_view(
  core: runtime_core.Core,
  address: String,
  field_kind: String,
) -> tree_schema.ViewSchema {
  let located = case dict.get(core.channels, address) {
    Ok(state) -> Ok(state)
    Error(Nil) -> dict.get(core.detached, address)
  }
  let assert Ok(channel.TreeState(state)) = located
  let current =
    tree_kernel.stored_schema(state)
    |> tree_schema.stored_to_json
    |> json.to_string
  let title =
    "\"title\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.string\"]}"
  let score =
    "\"score\":{\"kind\":\""
    <> field_kind
    <> "\",\"types\":[\"com.fluidframework.leaf.number\"]},"
  current
  |> string.replace(title, score <> title)
  |> tree_schema.view_from_string
  |> expect.to_be_ok
}

fn optional_title_view(
  core: runtime_core.Core,
  address: String,
) -> tree_schema.ViewSchema {
  let located = case dict.get(core.channels, address) {
    Ok(state) -> Ok(state)
    Error(Nil) -> dict.get(core.detached, address)
  }
  let assert Ok(channel.TreeState(state)) = located
  tree_kernel.stored_schema(state)
  |> tree_schema.stored_to_json
  |> json.to_string
  |> string.replace(
    "\"title\":{\"kind\":\"Value\"",
    "\"title\":{\"kind\":\"Optional\"",
  )
  |> tree_schema.view_from_string
  |> expect.to_be_ok
}

fn transaction_core() -> #(runtime_core.Core, String, tree_schema.ViewSchema) {
  let core = map_core()
  let address = "A/_C"
  let assert Ok(channel.TreeState(state)) = dict.get(core.channels, address)
  let view =
    tree_kernel.stored_schema(state)
    |> tree_schema.stored_to_json
    |> tree_schema.view_from_json
    |> expect.to_be_ok
  #(core, address, view)
}

fn detached_map_core() -> #(runtime_core.Core, String, tree_schema.ViewSchema) {
  let core = map_core()
  let assert Ok(channel.TreeState(source)) = dict.get(core.channels, "A/_C")
  let stored = tree_kernel.stored_schema(source)
  let view =
    stored
    |> tree_schema.stored_to_json
    |> tree_schema.view_from_json
    |> expect.to_be_ok
  let assert Ok(Some(initial)) = tree_kernel.read(source, [])
  let assert Some(compressor) = core.compressor
  let assert Ok(#(compressor, generated)) = fluid_ids.generate(compressor)
  let assert Ok(view_id) = fluid_ids.decompress(compressor, generated)
  let core = runtime_core.Core(..core, compressor: Some(compressor))
  let address = "A/_D"
  let core =
    runtime_core.create_detached_tree(
      core,
      address,
      stored,
      Some(initial),
      view_id,
    )
    |> expect.to_be_ok
  #(core, address, view)
}

fn identifier_core() -> #(runtime_core.Core, String, tree_schema.ViewSchema) {
  let root =
    identifier_fixture.full_root(
      identifier_fixture.point("child", "child"),
      [],
      [],
      [],
    )
  let seed =
    identifier_fixture.full_seed_input(root)
    |> runtime_core.bootstrap_seed
    |> expect.to_be_ok
  let assert runtime_core.Complete(core) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("identifier-reader", [], 0),
      seed,
    )
    |> expect.to_be_ok
  #(core, "A/_C", identifier_fixture.full_view())
}

fn transaction_wrong_view(
  core: runtime_core.Core,
  address: String,
) -> tree_schema.ViewSchema {
  let assert Ok(channel.TreeState(state)) = dict.get(core.channels, address)
  tree_kernel.stored_schema(state)
  |> tree_schema.stored_to_json
  |> json.to_string
  |> string.replace(
    "\"root\":{\"kind\":\"Value\"",
    "\"root\":{\"kind\":\"Optional\"",
  )
  |> tree_schema.view_from_string
  |> expect.to_be_ok
}

pub fn shared_tree_runtime_map_reads_check_channel_and_node_test() {
  let core = map_core()
  runtime_core.tree_map_get(core, "A/_C", ["items"], "missing")
  |> expect.to_equal(Ok(None))
  runtime_core.tree_map_entries(core, "A/_C", ["items"])
  |> expect.to_equal(Ok([]))
  runtime_core.tree_map_get(core, "A/missing", [], "key")
  |> expect.to_equal(Error(runtime_core.UnknownChannel("A/missing", 0)))
  runtime_core.tree_map_entries(core, "A/root", [])
  |> expect.to_equal(
    Error(runtime_core.WrongChannelType(
      "A/root",
      channel.TreeChannel,
      channel.MapChannel,
    )),
  )
  runtime_core.tree_map_entries(core, "A/_C", [])
  |> expect.to_equal(
    Error(runtime_core.TreeOperationFailed(
      "A/_C",
      tree_types.InvalidEdit([], "node is not a map"),
    )),
  )
  runtime_core.tree_map_get(core, "A/_C", ["items", "absent"], "")
  |> expect.to_equal(
    Error(runtime_core.TreeOperationFailed(
      "A/_C",
      tree_types.InvalidEdit(["items", "absent"], "field is absent"),
    )),
  )
}

pub fn shared_tree_runtime_map_delivery_ack_and_duplicate_test() {
  let writer = map_core()
  let reader = map_core_for("other", "50000000-0000-4000-8000-000000000005")
  let assert Ok(#(pending, local_events, [outbound])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.MapSet(["items"], "key", tree_types.StringValue("value")),
    ])
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(revision, tree_types.DefaultCommit, True, True),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(True))),
  ] = local_events
  let message = map_message(writer, outbound, 1)
  let assert Ok(#(reader, received)) =
    runtime_core.handle_sequenced(reader, message)
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(False))),
  ] = received.events
  runtime_core.tree_map_get(reader, "A/_C", ["items"], "key")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("value"))))
  let assert Ok(#(settled, acknowledged)) =
    runtime_core.handle_sequenced(pending, message)
  acknowledged.events
  |> expect.to_equal([
    #("A/_C", channel.TreeCommitSettled(revision, tree_types.FullyApplied)),
  ])
  settled.in_flight |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) = dict.get(settled.channels, "A/_C")
  tree_kernel.history_view(tree).pending |> expect.to_equal([])
  tree_kernel.history_view(tree).sequenced.trunk
  |> list.length
  |> expect.to_equal(1)
  let assert Ok(#(duplicate, received)) =
    runtime_core.handle_sequenced(reader, message)
  received.events |> expect.to_equal([])
  duplicate.channels |> expect.to_equal(reader.channels)
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(settled, "A/_C", [
      tree_types.MapDelete(["items"], "key"),
    ])
  let assert Ok(#(reader, received)) =
    runtime_core.handle_sequenced(reader, map_message(pending, outbound, 2))
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(False))),
  ] = received.events
  runtime_core.tree_map_entries(reader, "A/_C", ["items"])
  |> expect.to_equal(Ok([]))
}

pub fn shared_tree_runtime_retain_and_revert_commit_test() {
  let core = map_core()
  let address = "A/_C"
  let assert Ok(#(edited, events, [_])) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "key", tree_types.StringValue("value")),
    ])
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(revision, tree_types.DefaultCommit, True, True),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(True))),
  ] = events
  let assert Ok(#(retained, id)) =
    runtime_core.retain_tree_revertible(
      edited,
      address,
      revision,
      tree_types.DefaultCommit,
    )
  runtime_core.tree_revertible_is_valid(retained, address, id)
  |> expect.to_be_true
  let assert Ok(channel.TreeState(state)) = dict.get(retained.channels, address)
  let view =
    tree_kernel.stored_schema(state)
    |> tree_schema.stored_to_json
    |> tree_schema.view_from_json
    |> expect.to_be_ok
  let active =
    runtime_core.begin_tree_transaction(retained, address, view, [])
    |> expect.to_be_ok
  runtime_core.revert_tree(active, address, id) |> expect.to_be_error
  let #(retained, _) =
    runtime_core.abort_tree_transaction(active, address) |> expect.to_be_ok

  let assert Ok(#(reverted, events, _)) =
    runtime_core.revert_tree(retained, address, id)
  let assert [
    #("A/_C", channel.TreeCommitApplied(_, tree_types.UndoCommit, True, True)),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(True))),
  ] = events
  runtime_core.tree_map_get(reverted, address, ["items"], "key")
  |> expect.to_equal(Ok(None))
  let disposed =
    runtime_core.dispose_tree_revertible(reverted, address, id)
    |> expect.to_be_ok
  runtime_core.tree_revertible_is_valid(disposed, address, id)
  |> expect.to_be_false
}

pub fn shared_tree_runtime_detached_upgrade_installs_authored_state_test() {
  let #(core, address, _) = detached_map_core()
  let assert Ok(channel.TreeState(before)) = dict.get(core.detached, address)
  let optional =
    tree_kernel.stored_schema(before)
    |> tree_schema.stored_to_json
    |> json.to_string
    |> string.replace(
      "\"items\":{\"kind\":\"Value\"",
      "\"score\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.number\"]},\"items\":{\"kind\":\"Value\"",
    )
    |> tree_schema.view_from_string
    |> expect.to_be_ok
  let before_compressor = core.compressor
  tree_schema.can_view(tree_kernel.stored_schema(before), optional)
  |> expect.to_be_error

  let assert Ok(#(upgraded, events, [])) =
    runtime_core.submit_tree_upgrade(core, address, optional)

  let revision = applied_revision(events)
  events
  |> expect.to_equal([
    #(
      address,
      channel.TreeCommitApplied(revision, tree_types.DefaultCommit, True, False),
    ),
    #(address, channel.TreeEvent(tree_kernel.SchemaChanged(True))),
    #(address, channel.TreeCommitSettled(revision, tree_types.FullyApplied)),
  ])
  upgraded.compressor |> expect.to_not_equal(before_compressor)
  dict.has_key(upgraded.channels, address) |> expect.to_be_false
  let assert Ok(channel.TreeState(state)) = dict.get(upgraded.detached, address)
  tree_schema.can_view(tree_kernel.stored_schema(state), optional)
  |> expect.to_be_ok
  runtime_core.tree_read_view(upgraded, address, optional, ["score"])
  |> expect.to_equal(Ok(None))
}

pub fn shared_tree_runtime_detached_revertible_uses_one_authoritative_state_test() {
  let #(core, address, _) = detached_map_core()
  let assert Ok(#(first, first_events, [])) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "title", tree_types.StringValue("first")),
    ])
  let _ = applied_revision(first_events)
  let assert Ok(#(second, second_events, [])) =
    runtime_core.submit_tree_edits(first, address, [
      tree_types.MapSet(["items"], "title", tree_types.StringValue("second")),
    ])
  let revision = applied_revision(second_events)
  let assert Ok(#(retained, id)) =
    runtime_core.retain_tree_revertible(
      second,
      address,
      revision,
      tree_types.DefaultCommit,
    )
  dict.has_key(retained.channels, address) |> expect.to_be_false
  dict.has_key(retained.detached, address) |> expect.to_be_true
  runtime_core.tree_map_get(retained, address, ["items"], "title")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("second"))))

  let assert Ok(reference) = handle.reference_from_path("/" <> address)
  let assert Ok(#(attached, _, [_])) =
    runtime_core.set(
      retained,
      "A/root",
      "tree",
      handle.reference_to_json(reference),
    )
  dict.has_key(attached.channels, address) |> expect.to_be_true
  dict.has_key(attached.detached, address) |> expect.to_be_false
  runtime_core.tree_map_get(attached, address, ["items"], "title")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("second"))))

  let #(reverted, _, _) = case runtime_core.revert_tree(attached, address, id) {
    Ok(value) -> value
    Error(error) -> panic as { string.inspect(error) }
  }
  runtime_core.tree_map_get(reverted, address, ["items"], "title")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("first"))))
  let disposed =
    runtime_core.dispose_tree_revertible(reverted, address, id)
    |> expect.to_be_ok
  dict.has_key(disposed.channels, address) |> expect.to_be_true
  dict.has_key(disposed.detached, address) |> expect.to_be_false
  runtime_core.tree_revertible_is_valid(disposed, address, id)
  |> expect.to_be_false
}

pub fn shared_tree_runtime_detached_revert_reaches_peer_after_attach_test() {
  let #(core, address, _) = detached_map_core()
  let assert Ok(#(first, _, [])) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "title", tree_types.StringValue("first")),
    ])
  let assert Ok(#(second, events, [])) =
    runtime_core.submit_tree_edits(first, address, [
      tree_types.MapSet(["items"], "title", tree_types.StringValue("second")),
    ])
  let assert Ok(#(retained, id)) =
    runtime_core.retain_tree_revertible(
      second,
      address,
      applied_revision(events),
      tree_types.DefaultCommit,
    )
  let assert Ok(reference) = handle.reference_from_path("/" <> address)
  let assert Ok(#(attached, _, [attach])) =
    runtime_core.set(
      retained,
      "A/root",
      "tree",
      handle.reference_to_json(reference),
    )
  let peer = map_core_for("attach-peer", "70000000-0000-4000-8000-000000000007")
  let attach_message = map_message(attached, attach, 1)
  let assert Ok(#(attached, _)) =
    runtime_core.handle_sequenced(attached, attach_message)
  let assert Ok(#(peer, _)) =
    runtime_core.handle_sequenced(peer, attach_message)

  let assert Ok(#(reverted, _, undo)) =
    runtime_core.revert_tree(attached, address, id)
  let assert Ok(#(reverted, _)) =
    runtime_core.handle_sequenced(reverted, map_message(reverted, undo, 2))
  let peer_undo =
    runtime_core.handle_sequenced(peer, map_message(reverted, undo, 2))
  peer_undo |> expect.to_be_ok
  let assert Ok(#(peer, _)) = peer_undo

  runtime_core.tree_map_get(peer, address, ["items"], "title")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("first"))))
  runtime_core.tree_map_get(reverted, address, ["items"], "title")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("first"))))
}

pub fn shared_tree_runtime_datastore_attach_batch_keeps_later_allocation_test() {
  let core = map_core()
  let assert Ok(channel.TreeState(source)) = dict.get(core.channels, "A/_C")
  let stored = tree_kernel.stored_schema(source)
  let assert Ok(Some(initial)) = tree_kernel.read(source, [])
  let assert Some(compressor) = core.compressor
  let assert Ok(#(compressor, generated)) = fluid_ids.generate(compressor)
  let assert Ok(view_id) = fluid_ids.decompress(compressor, generated)
  let core = runtime_core.Core(..core, compressor: Some(compressor))
  let core =
    runtime_core.create_detached_data_store(core, "B") |> expect.to_be_ok
  let core =
    runtime_core.create_detached_tree(
      core,
      "B/tree",
      stored,
      Some(initial),
      view_id,
    )
    |> expect.to_be_ok
  let assert Ok(tree_reference) = handle.reference_from_path("/B/tree")
  let assert Ok(#(core, _, [])) =
    runtime_core.set(
      core,
      "B/root",
      "tree",
      handle.reference_to_json(tree_reference),
    )
  let assert Ok(store_reference) = handle.reference_from_path("/B/root")
  let assert Ok(#(attached, _, [attach])) =
    runtime_core.set(
      core,
      "A/root",
      "secondary",
      handle.reference_to_json(store_reference),
    )
  let assert Ok(#(edited, _, [edit])) =
    runtime_core.submit_tree_edits(attached, "B/tree", [
      tree_types.MapSet(
        ["items"],
        "after-attach",
        tree_types.StringValue("kept"),
      ),
    ])
  let attach_batch =
    fluid_container.decode(attach.contents, attach.metadata) |> expect.to_be_ok
  let edit_batch =
    fluid_container.decode(edit.contents, edit.metadata) |> expect.to_be_ok
  let assert Ok(#(grouped, [outbound])) =
    runtime_core.coalesce_outbound_operations(edited, [attach, edit])
  let batch =
    fluid_container.decode(outbound.contents, outbound.metadata)
    |> expect.to_be_ok
  allocation_count(batch)
  |> expect.to_equal(
    allocation_count(attach_batch) + allocation_count(edit_batch),
  )
  grouped.in_flight |> list.length |> expect.to_equal(1)
  let assert Ok(_) =
    runtime_core.handle_sequenced(grouped, map_message(grouped, outbound, 1))
  Nil
}

pub fn shared_tree_runtime_settles_satisfied_local_commit_test() {
  let core = map_core()
  let address = "A/_C"
  let assert Ok(#(pending, events, [outbound])) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "key", tree_types.StringValue("value")),
    ])
  let assert [#(address, channel.TreeCommitApplied(revision, _, True, True)), _] =
    events
  let assert Ok(#(_, ingested)) =
    runtime_core.handle_sequenced(pending, map_message(pending, outbound, 1))
  ingested.events
  |> expect.to_equal([
    #(address, channel.TreeCommitSettled(revision, tree_types.FullyApplied)),
  ])
}

pub fn shared_tree_runtime_settles_implicit_conflict_as_fully_dropped_test() {
  let writer = runtime_fixture.routed_core() |> expect.to_be_ok
  let peer = remote_writer_core()
  let address = "A/_C"
  let #(pending, events, local_outbound) =
    runtime_core.submit_tree_edits(writer, address, [
      tree_types.SetField(["title"], tree_types.StringValue("value")),
    ])
    |> expect.to_be_ok
  let local_outbound = list.first(local_outbound) |> expect.to_be_ok
  let revision = applied_revision(events)
  let #(_, _, schema_outbound) =
    runtime_core.submit_tree_upgrade(
      peer,
      address,
      upgraded_view(peer, address, "Optional"),
    )
    |> expect.to_be_ok
  let schema_outbound = list.first(schema_outbound) |> expect.to_be_ok
  let #(rebased, _) =
    runtime_core.handle_sequenced(
      pending,
      map_message(peer, schema_outbound, 3),
    )
    |> expect.to_be_ok
  let #(_, ingested) =
    runtime_core.handle_sequenced(
      rebased,
      map_message(writer, local_outbound, 4),
    )
    |> expect.to_be_ok
  ingested.events
  |> expect.to_equal([
    #(address, channel.TreeCommitSettled(revision, tree_types.FullyDropped)),
  ])
}

pub fn shared_tree_runtime_settles_explicit_violation_as_new_content_only_test() {
  let writer = map_core()
  let peer = map_core_for("other", "50000000-0000-4000-8000-000000000005")
  let address = "A/_C"
  let assert Ok(#(initial, _, [initial_outbound])) =
    runtime_core.submit_tree_edits(writer, address, [
      tree_types.MapSet(["items"], "key", tree_types.StringValue("before")),
    ])
  let initial_message = map_message(writer, initial_outbound, 1)
  let assert Ok(#(writer, _)) =
    runtime_core.handle_sequenced(initial, initial_message)
  let assert Ok(#(peer, _)) =
    runtime_core.handle_sequenced(peer, initial_message)
  let assert Ok(channel.TreeState(state)) = dict.get(writer.channels, address)
  let view =
    tree_kernel.stored_schema(state)
    |> tree_schema.stored_to_json
    |> tree_schema.view_from_json
    |> expect.to_be_ok
  let assert Ok(active) =
    runtime_core.begin_tree_transaction(writer, address, view, [
      ["items", "key"],
    ])
  let assert Ok(#(active, _, [])) =
    runtime_core.submit_tree_edits(active, address, [
      tree_types.MapSet(["items"], "key", tree_types.StringValue("after")),
    ])
  let assert Ok(#(pending, events, [local_outbound])) =
    runtime_core.commit_tree_transaction(active, address)
  let assert [#(address, channel.TreeCommitApplied(revision, _, True, True)), _] =
    events
  let assert Ok(#(_, _, [remote_outbound])) =
    runtime_core.submit_tree_edits(peer, address, [
      tree_types.MapDelete(["items"], "key"),
    ])
  let assert Ok(#(rebased, _)) =
    runtime_core.handle_sequenced(
      pending,
      map_message(peer, remote_outbound, 2),
    )
  let assert Ok(#(_, ingested)) =
    runtime_core.handle_sequenced(
      rebased,
      map_message(writer, local_outbound, 3),
    )
  ingested.events
  |> expect.to_equal([
    #(address, channel.TreeCommitSettled(revision, tree_types.NewContentOnly)),
  ])
}

pub fn shared_tree_runtime_map_absent_delete_keeps_submission_test() {
  let core = map_core()
  let assert Ok(#(pending, events, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.MapDelete(["items"], "absent"),
    ])
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(revision, tree_types.DefaultCommit, True, True),
    ),
  ] = events
  runtime_core.tree_map_entries(pending, "A/_C", ["items"])
  |> expect.to_equal(Ok([]))
  list.length(pending.in_flight) |> expect.to_equal(1)
  let assert Ok(channel.TreeState(tree)) = dict.get(pending.channels, "A/_C")
  tree_kernel.history_view(tree).pending |> list.length |> expect.to_equal(1)
  let assert Ok(#(settled, received)) =
    runtime_core.handle_sequenced(pending, map_message(core, outbound, 1))
  received.events
  |> expect.to_equal([
    #("A/_C", channel.TreeCommitSettled(revision, tree_types.FullyApplied)),
  ])
  settled.in_flight |> expect.to_equal([])
}

pub fn shared_tree_runtime_map_reconnect_preserves_pending_identity_test() {
  let core = map_core()
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.MapSet(["items"], "key", tree_types.StringValue("pending")),
    ])
  let assert Ok(reconnected) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected("rejoined", [], 0),
    )
  let assert Ok(#(resubmitted, [resent])) =
    runtime_core.resubmit(runtime_core.go_live(reconnected))
  resubmitted.channels |> expect.to_equal(pending.channels)
  resubmitted.compressor |> expect.to_equal(pending.compressor)
  let assert [runtime_core.InFlightBatch(batch_id: before, ..)] =
    pending.in_flight
  let assert [runtime_core.InFlightBatch(batch_id: after, ..)] =
    resubmitted.in_flight
  after |> expect.to_equal(before)
  resent.contents |> expect.to_equal(outbound.contents)
  let assert Ok(#(accepted, _)) =
    runtime_core.handle_sequenced(
      reconnected,
      map_message(pending, outbound, 1),
    )
  let assert Ok(#(ready, [])) =
    runtime_core.resubmit(runtime_core.go_live(accepted))
  ready.in_flight |> expect.to_equal([])
  runtime_core.tree_map_get(ready, "A/_C", ["items"], "key")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("pending"))))
}

pub fn shared_tree_runtime_map_pending_edits_cross_remote_test() {
  let core = map_core()
  let remote = map_core_for("other", "50000000-0000-4000-8000-000000000005")
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.MapSet(["items"], "local", tree_types.StringValue("first")),
      tree_types.MapSet(["items"], "local", tree_types.StringValue("second")),
    ])
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(remote, "A/_C", [
      tree_types.MapSet(["items"], "remote", tree_types.StringValue("peer")),
    ])
  let assert Ok(#(rebased, received)) =
    runtime_core.handle_sequenced(pending, map_message(remote, outbound, 1))
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(False))),
  ] = received.events
  runtime_core.tree_map_entries(rebased, "A/_C", ["items"])
  |> expect.to_equal(
    Ok([
      #("local", tree_types.StringValue("second")),
      #("remote", tree_types.StringValue("peer")),
    ]),
  )
  let assert Ok(#(resubmitted, [resent])) =
    runtime_core.resubmit(
      runtime_core.adopt_reconnect(
        rebased,
        runtime_fixture.connected("rejoined", [], 1),
      )
      |> expect.to_be_ok
      |> runtime_core.go_live,
    )
  let assert Ok(#(settled, _)) =
    runtime_core.handle_sequenced(
      resubmitted,
      map_message(resubmitted, resent, 2),
    )
  settled.in_flight |> expect.to_equal([])
  runtime_core.tree_map_entries(settled, "A/_C", ["items"])
  |> expect.to_equal(runtime_core.tree_map_entries(rebased, "A/_C", ["items"]))
}

pub fn shared_tree_runtime_map_invalid_batches_preserve_allocation_test() {
  let core = map_core()
  let untouched = map_core()
  let assert Some(compressor) = core.compressor
  let before = fluid_ids.serialize(compressor, True)
  let assert Ok(channel.TreeState(tree)) = dict.get(core.channels, "A/_C")
  let invalid = [
    tree_types.MapSet([], "key", tree_types.StringValue("bad")),
    tree_types.MapDelete(["items", "missing"], "key"),
    tree_types.MapSet(["items"], "key", tree_types.ObjectValue("unknown", [])),
    tree_types.MapSet(
      ["items"],
      "key",
      tree_types.MapValue("org.watershed.shared-tree.m2.DynamicMap", [
        #("duplicate", tree_types.StringValue("one")),
        #("duplicate", tree_types.StringValue("two")),
      ]),
    ),
  ]
  list.each(invalid, fn(edit) {
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.MapSet(["items"], "valid", tree_types.StringValue("value")),
      edit,
    ])
    |> expect.to_be_error()
    let assert Some(current) = core.compressor
    fluid_ids.serialize(current, True) |> expect.to_equal(before)
    let assert Ok(channel.TreeState(current)) = dict.get(core.channels, "A/_C")
    tree_kernel.snapshot(current) |> expect.to_equal(tree_kernel.snapshot(tree))
    tree_kernel.visible_data(current)
    |> expect.to_equal(tree_kernel.visible_data(tree))
    tree_kernel.history_view(current)
    |> expect.to_equal(tree_kernel.history_view(tree))
    core.in_flight |> expect.to_equal([])
    core.next_client_sequence_number |> expect.to_equal(1)
  })
  let following = [
    tree_types.MapSet(["items"], "next", tree_types.StringValue("accepted")),
  ]
  let assert Ok(#(attempted, events, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", following)
  let assert Ok(#(control, control_events, [control_outbound])) =
    runtime_core.submit_tree_edits(untouched, "A/_C", following)
  outbound |> expect.to_equal(control_outbound)
  events |> expect.to_equal(control_events)
  attempted.in_flight |> expect.to_equal(control.in_flight)
  attempted.channels |> expect.to_equal(control.channels)
  attempted.compressor |> expect.to_equal(control.compressor)
}

pub fn shared_tree_resolve_checks_handle_kind_and_view_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [view] = input.tree_views
  let assert Ok(root) = runtime_core.root_channel_address(core)
  let assert Ok(marker) = runtime_core.get(core, root, "tree")
  runtime_core.resolve_tree(core, marker, view.view)
  |> expect.to_equal(Ok("A/_C"))
  runtime_core.resolve_tree(core, handle.encode_handle(root), view.view)
  |> expect.to_be_error()
  let assert Ok(channel.TreeState(state)) = dict.get(core.channels, "A/_C")
  let schema =
    tree_kernel.stored_schema(state)
    |> tree_schema.stored_to_json
    |> json.to_string
  let incompatible =
    string.replace(
      schema,
      "\"root\":{\"kind\":\"Value\"",
      "\"root\":{\"kind\":\"Optional\"",
    )
  let assert Ok(other_view) = tree_schema.view_from_string(incompatible)
  runtime_core.resolve_tree(core, marker, other_view)
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_core_guards_each_view_access_atomically_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [initial] = input.tree_views
  let address = "A/_C"
  let optional = upgraded_view(core, address, "Optional")
  runtime_core.tree_compatibility(core, address, optional)
  |> expect.to_equal(Ok(tree_schema.Compatibility(False, True, False)))
  runtime_core.tree_read_view(core, address, optional, ["title"])
  |> expect.to_be_error()
  let assert Ok(#(upgraded, _, _)) =
    runtime_core.submit_tree_upgrade(core, address, optional)
  runtime_core.tree_read_view(upgraded, address, optional, ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue(""))))
  runtime_core.tree_read_view(upgraded, address, initial.view, ["title"])
  |> expect.to_be_error()
  runtime_core.tree_map_get_view(
    upgraded,
    address,
    initial.view,
    ["items"],
    "key",
  )
  |> expect.to_be_error()
  runtime_core.tree_map_entries_view(upgraded, address, initial.view, ["items"])
  |> expect.to_be_error()
  runtime_core.submit_tree_edits_view(upgraded, address, initial.view, [
    tree_types.SetField(["title"], tree_types.StringValue("stale")),
  ])
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_transaction_isolates_nested_edits_until_outer_commit_test() -> Nil {
  let #(core, address, view) = transaction_core()
  let assert Ok(active) =
    runtime_core.begin_tree_transaction(core, address, view, [])
  runtime_core.tree_transaction_depth(active) |> expect.to_equal(1)

  let assert Ok(#(active, events, outbound)) =
    runtime_core.submit_tree_edits_view(active, address, view, [
      tree_types.MapSet(
        ["items"],
        "transaction",
        tree_types.StringValue("outer"),
      ),
    ])
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  runtime_core.tree_map_get_view(
    active,
    address,
    view,
    ["items"],
    "transaction",
  )
  |> expect.to_equal(Ok(Some(tree_types.StringValue("outer"))))
  let assert Ok(channel.TreeState(committed)) = dict.get(core.channels, address)
  tree_kernel.map_get(committed, ["items"], "transaction")
  |> expect.to_equal(Ok(None))
  tree_kernel.history_view(committed).pending |> expect.to_equal([])

  let assert Ok(active) =
    runtime_core.begin_tree_transaction(active, address, view, [["items"]])
  runtime_core.tree_transaction_depth(active) |> expect.to_equal(2)
  let assert Ok(#(active, [], [])) =
    runtime_core.submit_tree_edits_view(active, address, view, [
      tree_types.MapSet(
        ["items"],
        "transaction",
        tree_types.StringValue("inner"),
      ),
    ])
  runtime_core.tree_map_get_view(
    active,
    address,
    view,
    ["items"],
    "transaction",
  )
  |> expect.to_equal(Ok(Some(tree_types.StringValue("inner"))))
  let assert Ok(#(active, [])) =
    runtime_core.abort_tree_transaction(active, address)
  runtime_core.tree_transaction_depth(active) |> expect.to_equal(1)
  runtime_core.tree_map_get_view(
    active,
    address,
    view,
    ["items"],
    "transaction",
  )
  |> expect.to_equal(Ok(Some(tree_types.StringValue("outer"))))

  let #(committed, events, outbounds) =
    runtime_core.commit_tree_transaction(active, address) |> expect.to_be_ok
  let assert [outbound] = outbounds
  runtime_core.tree_transaction_depth(committed) |> expect.to_equal(0)
  let assert [
    #(_, channel.TreeCommitApplied(_, tree_types.DefaultCommit, True, True)),
    #(address, channel.TreeEvent(tree_kernel.TreeChanged(True))),
  ] = events
  let decoded = fluid_container.decode(outbound.contents, outbound.metadata)
  decoded |> expect.to_be_ok
  let messages = case decoded {
    Ok(batch) -> batch.messages
    Error(_) -> []
  }
  messages |> list.length |> expect.to_equal(2)
  let allocation_first = case messages {
    [
      fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
      fluid_container.ContainerMessage(
        fluid_container.ChannelOperation(_, _),
        1,
        _,
      ),
    ] -> True
    _ -> False
  }
  allocation_first |> expect.to_be_true
  runtime_core.tree_map_get_view(
    committed,
    address,
    view,
    ["items"],
    "transaction",
  )
  |> expect.to_equal(Ok(Some(tree_types.StringValue("outer"))))
  let assert Ok(channel.TreeState(state)) =
    dict.get(committed.channels, address)
  list.length(tree_kernel.history_view(state).pending) |> expect.to_equal(1)
  Nil
}

pub fn shared_tree_runtime_transaction_abort_restores_document_summary_test() -> Nil {
  let #(core, address, view) = transaction_core()
  let assert Some(compressor) = core.compressor
  let assert Ok(summary_before) = fluid_ids.serialize(compressor, False)
  let assert Ok(ongoing_before) = fluid_ids.serialize(compressor, True)
  let assert Ok(active) =
    runtime_core.begin_tree_transaction(core, address, view, [])
  let #(active, edit_events, edit_outbound) =
    runtime_core.submit_tree_edits_view(active, address, view, [
      tree_types.MapSet(["items"], "discarded", tree_types.StringValue("value")),
    ])
    |> expect.to_be_ok
  edit_events |> expect.to_equal([])
  edit_outbound |> expect.to_equal([])

  let #(aborted, events) =
    runtime_core.abort_tree_transaction(active, address) |> expect.to_be_ok
  events |> expect.to_equal([])
  runtime_core.tree_transaction_depth(aborted) |> expect.to_equal(0)
  runtime_core.tree_map_get_view(aborted, address, view, ["items"], "discarded")
  |> expect.to_equal(Ok(None))
  aborted.in_flight |> expect.to_equal(core.in_flight)
  aborted.next_client_sequence_number
  |> expect.to_equal(core.next_client_sequence_number)
  let assert Some(compressor) = aborted.compressor
  fluid_ids.serialize(compressor, False)
  |> expect.to_equal(Ok(summary_before))
  fluid_ids.serialize(compressor, True)
  |> expect.to_not_equal(Ok(ongoing_before))
  Nil
}

pub fn shared_tree_runtime_transaction_noop_restores_base_core_test() -> Nil {
  let #(core, address, view) = transaction_core()
  let assert Ok(active) =
    runtime_core.begin_tree_transaction(core, address, view, [])
  let assert Ok(#(finished, events, outbound)) =
    runtime_core.commit_tree_transaction(active, address)
  finished |> expect.to_equal(core)
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  Nil
}

pub fn shared_tree_runtime_transaction_rejects_wrong_owner_and_lifecycle_test() -> Nil {
  let #(core, address, view) = transaction_core()
  runtime_core.commit_tree_transaction(core, address) |> expect.to_be_error
  runtime_core.abort_tree_transaction(core, address) |> expect.to_be_error

  let assert Ok(active) =
    runtime_core.begin_tree_transaction(core, address, view, [])
  runtime_core.begin_tree_transaction(active, "A/root", view, [])
  |> expect.to_be_error
  runtime_core.submit_tree_edits(active, "A/root", [
    tree_types.SetField([], tree_types.StringValue("wrong tree")),
  ])
  |> expect.to_be_error
  let other_view = transaction_wrong_view(core, address)
  runtime_core.begin_tree_transaction(active, address, other_view, [])
  |> expect.to_be_error
  runtime_core.submit_tree_upgrade(active, address, other_view)
  |> expect.to_be_error
  let assert Ok(#(aborted, [])) =
    runtime_core.abort_tree_transaction(active, address)
  aborted |> expect.to_equal(core)
  Nil
}

pub fn shared_tree_runtime_transaction_guards_document_transitions_test() -> Nil {
  let #(core, address, view) = transaction_core()
  runtime_core.begin_tree_transaction(core, address, view, [["missing"]])
  |> expect.to_be_error
  let assert Ok(active) =
    runtime_core.begin_tree_transaction(core, address, view, [])
  runtime_core.is_synced(active) |> expect.to_be_false
  runtime_core.summary_channels(active) |> expect.to_be_error
  runtime_core.capture_summary(active) |> expect.to_be_error
  runtime_core.pending_summary_evidence(active) |> expect.to_be_error
  runtime_core.resubmit(active) |> expect.to_be_error
  let peer = map_core_for("peer", "50000000-0000-4000-8000-000000000005")
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(peer, address, [
      tree_types.MapSet(["items"], "remote", tree_types.StringValue("value")),
    ])
  runtime_core.handle_sequenced(active, map_message(peer, outbound, 1))
  |> expect.to_be_error
  runtime_core.adopt_reconnect(
    active,
    runtime_fixture.connected("reconnected", [], 0),
  )
  |> expect.to_be_error
  Nil
}

pub fn shared_tree_equivalent_upgrade_does_not_allocate_or_submit_test() -> Nil {
  let assert Ok(before) = runtime_fixture.routed_core()
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [tree_view] = input.tree_views
  let assert Ok(address) = fluid_container.route_key(tree_view.route)
  let assert Some(before_compressor) = before.compressor
  let before_serialized = fluid_ids.serialize(before_compressor, True)
  let assert Ok(channel.TreeState(before_tree)) =
    dict.get(before.channels, address)

  let assert Ok(#(after, events, outbound)) =
    runtime_core.submit_tree_upgrade(before, address, tree_view.view)

  after |> expect.to_equal(before)
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  let assert Some(after_compressor) = after.compressor
  fluid_ids.serialize(after_compressor, True)
  |> expect.to_equal(before_serialized)
  after.next_client_sequence_number
  |> expect.to_equal(before.next_client_sequence_number)
  after.in_flight |> expect.to_equal(before.in_flight)
  let assert Ok(channel.TreeState(after_tree)) =
    dict.get(after.channels, address)
  tree_kernel.history_view(after_tree).pending
  |> expect.to_equal(tree_kernel.history_view(before_tree).pending)
}

pub fn shared_tree_invalid_upgrade_preserves_submission_state_test() -> Nil {
  let assert Ok(before) = runtime_fixture.routed_core()
  let assert Ok(control) = runtime_fixture.routed_core()
  let address = "A/_C"
  let invalid = upgraded_view(before, address, "Value")
  let assert Some(before_compressor) = before.compressor
  let before_serialized = fluid_ids.serialize(before_compressor, True)

  runtime_core.submit_tree_upgrade(before, address, invalid)
  |> expect.to_be_error()

  let assert Some(after_compressor) = before.compressor
  fluid_ids.serialize(after_compressor, True)
  |> expect.to_equal(before_serialized)
  before.next_client_sequence_number |> expect.to_equal(1)
  before.in_flight |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) = dict.get(before.channels, address)
  tree_kernel.history_view(tree).pending |> expect.to_equal([])
  let valid = upgraded_view(before, address, "Optional")
  runtime_core.submit_tree_upgrade(before, address, valid)
  |> expect.to_equal(runtime_core.submit_tree_upgrade(control, address, valid))
}

pub fn shared_tree_upgrade_submits_schema_commit_atomically_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let address = "A/_C"
  let view = upgraded_view(core, address, "Optional")
  let assert Ok(#(pending, events, [outbound])) =
    runtime_core.submit_tree_upgrade(core, address, view)

  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, True, False),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.SchemaChanged(True))),
  ] = events
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      1,
      _,
    ),
  ] = batch.messages
  pending.next_client_sequence_number
  |> expect.to_equal(core.next_client_sequence_number + 1)
  let assert [_] = pending.in_flight
  let assert Ok(channel.TreeState(tree)) = dict.get(pending.channels, address)
  let assert [_] = tree_kernel.history_view(tree).pending
  tree_schema.can_view(tree_kernel.stored_schema(tree), view)
  |> expect.to_equal(Ok(Nil))
}

pub fn shared_tree_upgrade_reconnects_before_ack_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let address = "A/_C"
  let view = upgraded_view(core, address, "Optional")
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_upgrade(core, address, view)
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(resent, [replayed])) =
    runtime_core.resubmit(runtime_core.go_live(rejoined))

  replayed.contents |> expect.to_equal(outbound.contents)
  let assert [runtime_core.InFlightBatch(batch_id: before_id, ..)] =
    pending.in_flight
  let assert [runtime_core.InFlightBatch(batch_id: after_id, ..)] =
    resent.in_flight
  after_id |> expect.to_equal(before_id)
  let assert Ok(channel.TreeState(tree)) = dict.get(resent.channels, address)
  tree_schema.can_view(tree_kernel.stored_schema(tree), view)
  |> expect.to_equal(Ok(Nil))
}

pub fn shared_tree_upgrade_ack_before_reconnect_is_not_resubmitted_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let address = "A/_C"
  let view = upgraded_view(core, address, "Optional")
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_upgrade(core, address, view)
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let accepted =
    types.SequencedDocumentMessage(
      ..from_outbound(outbound),
      client_id: Some(pending.client_id),
      sequence_number: 3,
    )
  let assert Ok(#(caught_up, _)) =
    runtime_core.handle_sequenced(rejoined, accepted)
  let assert Ok(#(ready, [])) =
    runtime_core.resubmit(runtime_core.go_live(caught_up))
  ready.in_flight |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) = dict.get(ready.channels, address)
  tree_kernel.history_view(tree).pending |> expect.to_equal([])
}

pub fn shared_tree_upgrade_duplicate_ack_is_ignored_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let address = "A/_C"
  let view = upgraded_view(core, address, "Optional")
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_upgrade(core, address, view)
  let acknowledged =
    map_message(pending, outbound, pending.last_seen_sequence_number + 1)
  let assert Ok(#(settled, _)) =
    runtime_core.handle_sequenced(pending, acknowledged)
  let assert Ok(#(duplicate, received)) =
    runtime_core.handle_sequenced(settled, acknowledged)
  received.events |> expect.to_equal([])
  duplicate.channels |> expect.to_equal(settled.channels)
  duplicate.in_flight |> expect.to_equal([])
}

pub fn shared_tree_upgrade_replay_summary_round_trips_and_continues_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let address = "A/_C"
  let view = upgraded_view(writer, address, "Optional")
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_upgrade(writer, address, view)
  let settled = case
    runtime_core.handle_sequenced(core, map_message(pending, outbound, 3))
  {
    Ok(#(value, _)) -> value
    Error(error) -> panic as { "ack: " <> string.inspect(error) }
  }
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), _, _),
    fluid_container.ContainerMessage(operation, _, _),
  ] = batch.messages
  let replay_message =
    types.SequencedDocumentMessage(
      ..batch_message([operation]),
      client_id: Some(pending.client_id),
      sequence_number: 4,
      client_sequence_number: outbound.client_sequence_number,
      reference_sequence_number: outbound.reference_sequence_number,
    )
  let #(replayed, replay) = case
    runtime_core.handle_sequenced(settled, replay_message)
  {
    Ok(value) -> value
    Error(error) -> panic as { "replay: " <> string.inspect(error) }
  }
  let assert [
    #(_, channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False)),
  ] = replay.events
  let assert Ok(channel.TreeState(tree)) = dict.get(replayed.channels, address)
  let assert Some(compressor) = replayed.compressor
  let snapshot = tree_kernel.snapshot(tree) |> expect.to_be_ok()
  let wire = tree_summary.to_wire(snapshot) |> expect.to_be_ok()
  let encoded =
    tree_summary_codec.encode(
      wire,
      fluid_ids.local_session(compressor),
      codec.EncodeContext(
        codec.Fluid310,
        compressor,
        Some(tree_kernel.stored_schema(tree)),
      ),
    )
    |> expect.to_be_ok()
  let decoded =
    tree_summary_codec.decode(
      encoded,
      None,
      fluid_ids.local_session(compressor),
      codec.DecodeContext(codec.Fluid310, compressor),
    )
    |> expect.to_be_ok()
  let assert Ok(next_revision) =
    fluid_ids.stable_id("70000000-0000-4000-8000-000000000007")
  let restored_snapshot =
    tree_summary.from_wire(
      decoded,
      next_revision,
      compressor,
      replayed.last_seen_sequence_number,
      replayed.minimum_sequence_number,
    )
    |> expect.to_be_ok()
  let restored =
    tree_kernel.restore(
      restored_snapshot,
      next_revision,
      fluid_ids.local_session(compressor),
      view,
    )
    |> expect.to_be_ok()
  let order =
    tree_change.identity_order([#(next_revision, -1)]) |> expect.to_be_ok()
  let _ =
    tree_kernel.apply_local(
      restored,
      next_revision,
      order,
      tree_types.SetField(["score"], tree_types.NumberValue(9.0)),
    )
    |> expect.to_be_ok()
  Nil
}

pub fn shared_tree_upgrade_retry_ack_uses_its_authored_schema_test() -> Nil {
  let assert Ok(local) = runtime_fixture.routed_core()
  let remote = remote_writer_core()
  let address = "A/_C"
  let view = upgraded_view(local, address, "Optional")
  let assert Ok(#(first_pending, _, [first_outbound])) =
    runtime_core.submit_tree_upgrade(local, address, view)
  let assert Ok(#(remote_pending, _, [remote_outbound])) =
    runtime_core.submit_tree_edits(remote, address, [
      tree_types.SetField(["title"], tree_types.StringValue("competing")),
    ])
  let assert Ok(#(lost, _)) =
    runtime_core.handle_sequenced(
      first_pending,
      map_message(remote_pending, remote_outbound, 3),
    )
  let assert Ok(#(retry_pending, _, [retry_outbound])) =
    runtime_core.submit_tree_upgrade(lost, address, view)
  let assert Ok(#(first_acked, _)) =
    runtime_core.handle_sequenced(
      retry_pending,
      map_message(retry_pending, first_outbound, 4),
    )
  let assert Ok(#(settled, _)) =
    runtime_core.handle_sequenced(
      first_acked,
      map_message(first_acked, retry_outbound, 5),
    )
  let assert Ok(channel.TreeState(tree)) = dict.get(settled.channels, address)

  tree_kernel.history_view(tree).pending |> expect.to_equal([])
  tree_schema.can_view(tree_kernel.stored_schema(tree), view)
  |> expect.to_equal(Ok(Nil))
}

pub fn shared_tree_upgrade_retry_after_schema_race_uses_its_authored_schema_test() -> Nil {
  let assert Ok(local) = runtime_fixture.routed_core()
  let remote = remote_writer_core()
  let address = "A/_C"
  let first_view = optional_title_view(local, address)
  let competing_view = upgraded_view(remote, address, "Optional")
  let #(first_pending, _, first_outbounds) =
    runtime_core.submit_tree_upgrade(local, address, first_view)
    |> expect.to_be_ok()
  let assert [first_outbound] = first_outbounds
  let #(remote_pending, _, remote_outbounds) =
    runtime_core.submit_tree_upgrade(remote, address, competing_view)
    |> expect.to_be_ok()
  let assert [remote_outbound] = remote_outbounds
  let #(lost, _) =
    runtime_core.handle_sequenced(
      first_pending,
      map_message(remote_pending, remote_outbound, 3),
    )
    |> expect.to_be_ok()
  let retry_view = optional_title_view(lost, address)
  let #(retry_pending, _, retry_outbounds) =
    runtime_core.submit_tree_upgrade(lost, address, retry_view)
    |> expect.to_be_ok()
  let assert [retry_outbound] = retry_outbounds
  let first_acked =
    runtime_core.handle_sequenced(
      retry_pending,
      map_message(retry_pending, first_outbound, 4),
    )
    |> expect.to_be_ok()
    |> fn(result) { result.0 }
  let settled =
    runtime_core.handle_sequenced(
      first_acked,
      map_message(first_acked, retry_outbound, 5),
    )
    |> expect.to_be_ok()
    |> fn(result) { result.0 }
  let assert Ok(channel.TreeState(tree)) = dict.get(settled.channels, address)

  tree_kernel.history_view(tree).pending |> expect.to_equal([])
  tree_schema.can_view(tree_kernel.stored_schema(tree), retry_view)
  |> expect.to_equal(Ok(Nil))
}

pub fn shared_tree_upgrade_reconnects_with_dependent_data_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(reader) =
    runtime_fixture.routed_core_for(
      "other",
      "50000000-0000-4000-8000-000000000005",
    )
  let address = "A/_C"
  let view = upgraded_view(core, address, "Optional")
  let assert Ok(#(upgraded, _, [_])) =
    runtime_core.submit_tree_upgrade(core, address, view)
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(upgraded, address, [
      tree_types.SetField(["score"], tree_types.NumberValue(7.0)),
    ])
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(resent, [upgrade_outbound, data_outbound])) =
    runtime_core.resubmit(runtime_core.go_live(rejoined))

  runtime_core.tree_read(resent, address, ["score"])
  |> expect.to_equal(Ok(Some(tree_types.NumberValue(7.0))))
  let assert Ok(#(reader, _)) =
    runtime_core.handle_sequenced(
      reader,
      map_message(resent, upgrade_outbound, 3),
    )
  let assert Ok(#(reader, _)) =
    runtime_core.handle_sequenced(reader, map_message(resent, data_outbound, 4))
  runtime_core.tree_read(reader, address, ["score"])
  |> expect.to_equal(Ok(Some(tree_types.NumberValue(7.0))))
}

pub fn shared_tree_losing_upgrade_resubmits_empty_commit_test() -> Nil {
  let assert Ok(left) =
    runtime_fixture.routed_core_for(
      "left",
      "50000000-0000-4000-8000-000000000005",
    )
  let assert Ok(right) =
    runtime_fixture.routed_core_for(
      "right",
      "60000000-0000-4000-8000-000000000006",
    )
  let address = "A/_C"
  let left_view = upgraded_view(left, address, "Optional")
  let right_view = optional_title_view(right, address)
  let assert Ok(#(left, _, [left_outbound])) =
    runtime_core.submit_tree_upgrade(left, address, left_view)
  let assert Ok(#(right, _, [_])) =
    runtime_core.submit_tree_upgrade(right, address, right_view)
  let assert Ok(#(right, _)) =
    runtime_core.handle_sequenced(right, map_message(left, left_outbound, 3))
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      right,
      runtime_fixture.connected("right-next", [], 3),
    )
  let assert Ok(#(resent, [outbound])) =
    runtime_core.resubmit(runtime_core.go_live(rejoined))
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let operations =
    list.filter(batch.messages, fn(message) {
      case message.kind {
        fluid_container.ChannelOperation(_, _) -> True
        _ -> False
      }
    })
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(_, contents),
      _,
      _,
    ),
  ] = operations
  let assert Some(compressor) = resent.compressor
  let assert Ok(channel.TreeState(tree)) = dict.get(resent.channels, address)
  let assert Ok(#(commit, _)) =
    tree_runtime.decode_message(json.to_string(contents), tree, compressor)
  shared_change.to_changes(commit.change) |> expect.to_equal([])
}

pub fn shared_tree_upgrade_after_losing_upgrade_resubmits_test() -> Nil {
  let assert Ok(left) =
    runtime_fixture.routed_core_for(
      "left",
      "50000000-0000-4000-8000-000000000005",
    )
  let assert Ok(right) =
    runtime_fixture.routed_core_for(
      "right",
      "60000000-0000-4000-8000-000000000006",
    )
  let address = "A/_C"
  let left_view = upgraded_view(left, address, "Optional")
  let right_view = optional_title_view(right, address)
  let assert Ok(#(left, _, [left_outbound])) =
    runtime_core.submit_tree_upgrade(left, address, left_view)
  let assert Ok(#(right, _, [_])) =
    runtime_core.submit_tree_upgrade(right, address, right_view)
  let assert Ok(#(right, _)) =
    runtime_core.handle_sequenced(right, map_message(left, left_outbound, 3))
  let next_view = optional_title_view(right, address)
  let assert Ok(#(right, _, [_])) =
    runtime_core.submit_tree_upgrade(right, address, next_view)
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      right,
      runtime_fixture.connected("right-next", [], 3),
    )
  let assert Ok(#(resent, [losing, upgrade])) =
    runtime_core.resubmit(runtime_core.go_live(rejoined))
  let assert Ok(#(reader, _)) =
    runtime_core.handle_sequenced(left, map_message(resent, losing, 4))
  let assert Ok(#(reader, _)) =
    runtime_core.handle_sequenced(reader, map_message(resent, upgrade, 5))

  runtime_core.tree_read(reader, address, ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue(""))))
}

pub fn shared_tree_resubmit_keeps_identity_and_visible_state_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("pending")),
    ])
  let assert Ok(reconnected) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "reader-next",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(resubmitted, [outbound])) =
    runtime_core.resubmit(runtime_core.go_live(reconnected))
  resubmitted.channels |> expect.to_equal(pending.channels)
  resubmitted.compressor |> expect.to_equal(pending.compressor)
  outbound.reference_sequence_number
  |> expect.to_equal(pending.last_seen_sequence_number)
  let assert [runtime_core.InFlightBatch(batch_id: before_id, ..)] =
    pending.in_flight
  let assert [
    runtime_core.InFlightBatch(client_id: "reader-next", batch_id: after_id, ..),
  ] = resubmitted.in_flight
  after_id |> expect.to_equal(before_id)
}

pub fn shared_tree_resubmit_preserves_grouped_and_separate_batches_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(first, _, [initial])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("first")),
      tree_types.SetField(["title"], tree_types.StringValue("second")),
    ])
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(first, "A/_C", [
      tree_types.SetField(["note"], tree_types.StringValue("third")),
    ])
  let assert Ok(#(rebuilt, [one, two])) =
    runtime_core.resubmit(
      runtime_core.adopt_reconnect(
        pending,
        runtime_fixture.connected(
          "rejoined",
          [],
          pending.last_seen_sequence_number,
        ),
      )
      |> expect.to_be_ok
      |> runtime_core.go_live,
    )
  let assert [
    runtime_core.InFlightBatch(batch_id: old_one, ..),
    runtime_core.InFlightBatch(batch_id: old_two, ..),
  ] = pending.in_flight
  let assert [
    runtime_core.InFlightBatch(batch_id: new_one, ..),
    runtime_core.InFlightBatch(batch_id: new_two, ..),
  ] = rebuilt.in_flight
  new_one |> expect.to_equal(old_one)
  new_two |> expect.to_equal(old_two)
  let assert Ok(original) =
    fluid_container.decode(initial.contents, initial.metadata)
  let assert Ok(first_batch) =
    fluid_container.decode(one.contents, one.metadata)
  let assert Ok(second_batch) =
    fluid_container.decode(two.contents, two.metadata)
  list.length(first_batch.messages)
  |> expect.to_equal(list.length(original.messages))
  list.length(second_batch.messages) |> expect.to_equal(2)
  first_batch.metadata |> expect.to_equal(original.metadata)
}

pub fn shared_tree_resubmit_derives_unstamped_tree_batch_identity_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(core, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("pending")),
    ])
  let assert [runtime_core.InFlightBatch(..) as pending] = core.in_flight
  let core =
    runtime_core.Core(..core, in_flight: [
      runtime_core.InFlightBatch(..pending, batch_id: None),
    ])
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected("rejoined", [], core.last_seen_sequence_number),
    )
  let assert Ok(#(core, [first])) =
    runtime_core.resubmit(runtime_core.go_live(core))
  let assert Ok(batch) = fluid_container.decode(first.contents, first.metadata)
  let assert Some(metadata) = batch.metadata
  json.parse(json.to_string(metadata), decode.at(["batchId"], decode.string))
  |> expect.to_equal(Ok("reader_[1]"))
  let assert [fluid_container.ContainerMessage(_, 0, Some(metadata)), ..] =
    batch.messages
  json.parse(json.to_string(metadata), decode.at(["batchId"], decode.string))
  |> expect.to_equal(Ok("reader_[1]"))
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected(
        "rejoined-again",
        [],
        core.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(core, [second])) =
    runtime_core.resubmit(runtime_core.go_live(core))
  second.contents |> expect.to_equal(first.contents)
  second.metadata |> expect.to_equal(first.metadata)
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(core, map_message(core, second, 3))
  core.in_flight |> expect.to_equal([])
}

pub fn shared_tree_resubmit_does_not_duplicate_old_session_ack_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("accepted")),
    ])
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let old_echo =
    types.SequencedDocumentMessage(
      ..from_outbound(outbound),
      client_id: Some(pending.client_id),
    )
  let #(caught_up, _) =
    runtime_core.handle_sequenced(rejoined, old_echo) |> expect.to_be_ok
  let assert Ok(#(ready, [])) =
    runtime_core.resubmit(runtime_core.go_live(caught_up))
  ready.in_flight |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) = dict.get(ready.channels, "A/_C")
  tree_kernel.history_view(tree).pending |> expect.to_equal([])
}

pub fn shared_tree_resubmit_after_remote_rebase_keeps_pending_batch_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(first, _, [accepted])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("accepted")),
    ])
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(first, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("remaining")),
    ])
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let old_echo =
    types.SequencedDocumentMessage(
      ..from_outbound(accepted),
      client_id: Some(pending.client_id),
    )
  let #(caught_up, _) =
    runtime_core.handle_sequenced(rejoined, old_echo) |> expect.to_be_ok
  let assert Ok(#(ready, [resent])) =
    runtime_core.resubmit(runtime_core.go_live(caught_up))
  let assert [runtime_core.InFlightBatch(batch_id: old_id, ..)] =
    caught_up.in_flight
  let assert [runtime_core.InFlightBatch(batch_id: new_id, ..)] =
    ready.in_flight
  new_id |> expect.to_equal(old_id)
  resent.reference_sequence_number |> expect.to_equal(3)
  runtime_core.tree_read(ready, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("remaining"))))
}

pub fn shared_tree_resubmit_includes_rebase_rollback_allocation_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("pending")),
    ])
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Some(compressor) = pending.compressor
  let assert Ok(input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [remote] = input.operations
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let #(caught_up, _) =
    runtime_core.handle_sequenced(rejoined, remote) |> expect.to_be_ok
  let assert Ok(#(ready, [resent])) =
    runtime_core.resubmit(runtime_core.go_live(caught_up))
  let assert Ok(batch) =
    fluid_container.decode(resent.contents, resent.metadata)
  let allocations =
    list.filter(batch.messages, fn(message) {
      case message.kind {
        fluid_container.IdAllocation(_) -> True
        _ -> False
      }
    })
  list.length(allocations) |> expect.to_equal(2)
  resent.reference_sequence_number |> expect.to_equal(3)
  let assert Some(compressor) = ready.compressor
  let #(_, next_range) = fluid_ids.take_creation_range(compressor)
  next_range |> expect.to_equal(None)
  let own_ack =
    types.SequencedDocumentMessage(
      ..from_outbound(resent),
      client_id: Some("rejoined"),
      sequence_number: 4,
    )
  let #(acknowledged, _) =
    runtime_core.handle_sequenced(ready, own_ack) |> expect.to_be_ok
  acknowledged.in_flight |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) =
    dict.get(acknowledged.channels, "A/_C")
  tree_kernel.history_view(tree).pending |> expect.to_equal([])
}

pub fn issue26_dropped_directory_before_final_plain_tree_batch_test() -> Nil {
  assert_dropped_directory_before_final_tree_batch(False)
}

pub fn issue26_dropped_directory_before_final_coalesced_tree_batch_test() -> Nil {
  assert_dropped_directory_before_final_tree_batch(True)
}

fn assert_dropped_directory_before_final_tree_batch(coalesced: Bool) -> Nil {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let assert Ok(reader) =
    runtime_core.create_detached(reader, "A/dir", channel.InitDirectory)
  let assert Ok(#(reader, _, attachments)) =
    runtime_core.set(
      reader,
      "A/root",
      "directory",
      handle.encode_handle("A/dir"),
    )
  let #(reader, writer) =
    deliver_issue26_operations(reader, writer, reader.client_id, attachments)
  let assert Ok(#(reader, _, [created])) =
    runtime_core.directory_create_subdirectory(reader, "A/dir", "/", "stale")
  let #(reader, writer) =
    deliver_issue26_operations(reader, writer, reader.client_id, [created])
  reader.in_flight |> expect.to_equal([])
  let assert Ok(#(reader, _, [_])) =
    runtime_core.directory_set(
      reader,
      "A/dir",
      "/stale",
      "lost",
      json.string("unacknowledged"),
    )
  let assert [
    runtime_core.InFlightBatch(
      pending: [
        runtime_core.InFlightOperation(
          operation: channel.DirectoryOperation(stale_operation, message_id),
          ..,
        ),
      ],
      ..,
    ),
  ] = reader.in_flight
  let assert Ok(#(reader, _, [first])) =
    runtime_core.submit_tree_edits(reader, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("local-first")),
    ])
  let reader = case coalesced {
    False -> reader
    True -> {
      let assert Ok(#(reader, _, [second])) =
        runtime_core.submit_tree_edits(reader, "A/_C", [
          tree_types.SetField(["title"], tree_types.StringValue("local-last")),
        ])
      let assert Ok(#(reader, [_])) =
        runtime_core.coalesce_outbound_operations(reader, [first, second])
      reader
    }
  }
  let assert [
    directory_entry,
    runtime_core.InFlightBatch(
      items: original_items,
      pending: original_pending,
      batch_id: original_batch_id,
      ..,
    ),
  ] = reader.in_flight
  case coalesced {
    False -> original_pending |> expect.to_equal([])
    True -> { list.length(original_pending) > 1 } |> expect.to_be_true
  }
  let original_ranges =
    list.filter_map(original_items, fn(item) {
      case item {
        fluid_container.IdAllocation(range) -> Ok(range)
        _ -> Error(Nil)
      }
    })
  let assert Some(compressor) = reader.compressor
  let #(_, before_catch_up) = fluid_ids.take_creation_range(compressor)
  before_catch_up |> expect.to_equal(None)
  let assert Ok(#(writer, _, [deleted])) =
    runtime_core.directory_delete_subdirectory(writer, "A/dir", "/", "stale")
  let deletion =
    map_message(writer, deleted, reader.last_seen_sequence_number + 1)
  let assert Ok(#(writer, _)) = runtime_core.handle_sequenced(writer, deletion)
  let assert Ok(#(writer, _, [remote])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("remote")),
    ])
  let remote_message =
    map_message(writer, remote, writer.last_seen_sequence_number + 1)
  let assert Ok(#(writer, _)) =
    runtime_core.handle_sequenced(writer, remote_message)
  let assert Ok(reader) =
    runtime_core.adopt_reconnect(
      reader,
      runtime_fixture.connected(
        "reader-rejoined",
        [],
        writer.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(reader, _)) = runtime_core.handle_sequenced(reader, deletion)
  let assert Ok(#(reader, _)) =
    runtime_core.handle_sequenced(reader, remote_message)
  let reader = runtime_core.go_live(reader)
  let assert [retained_directory, _] = reader.in_flight
  retained_directory |> expect.to_equal(directory_entry)
  let assert Ok(channel.DirectoryState(directory)) =
    dict.get(reader.channels, "A/dir")
  let #(_, dropped) =
    directory_kernel.resubmit(
      directory,
      stale_operation,
      message_id,
      client_id.to_int(reader.client_id),
    )
  dropped |> expect.to_equal(None)
  let assert Some(compressor) = reader.compressor
  let assert #(_, Some(rebase_range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Some(ids) = rebase_range.ids
  { ids.count > 0 } |> expect.to_be_true
  let assert Ok(channel.TreeState(tree)) = dict.get(reader.channels, "A/_C")
  let assert Ok(prepared) = tree_kernel.resubmit_commits_with_schema(tree)
  let expected_tree_count = case coalesced {
    False -> 1
    True -> 2
  }
  list.length(prepared) |> expect.to_equal(expected_tree_count)
  let starting_csn = reader.next_client_sequence_number
  let checkpoint = reader.last_seen_sequence_number
  let assert Ok(#(reader, [resent])) = runtime_core.resubmit(reader)
  resent.client_sequence_number |> expect.to_equal(starting_csn)
  resent.reference_sequence_number |> expect.to_equal(checkpoint)
  reader.next_client_sequence_number |> expect.to_equal(starting_csn + 1)
  let assert [
    runtime_core.InFlightBatch(
      batch_id: rebuilt_batch_id,
      pending: rebuilt_pending,
      ..,
    ),
  ] = reader.in_flight
  rebuilt_batch_id |> expect.to_equal(original_batch_id)
  let assert Ok(batch) =
    fluid_container.decode(resent.contents, resent.metadata)
  let #(allocations, operations) =
    list.partition(batch.messages, fn(message) {
      case message.kind {
        fluid_container.IdAllocation(_) -> True
        _ -> False
      }
    })
  list.map(allocations, fn(message) {
    let assert fluid_container.IdAllocation(range) = message.kind
    range
  })
  |> expect.to_equal(list.append(original_ranges, [rebase_range]))
  list.take(batch.messages, list.length(allocations))
  |> expect.to_equal(allocations)
  list.length(operations) |> expect.to_equal(expected_tree_count)
  case coalesced {
    False -> rebuilt_pending |> expect.to_equal([])
    True ->
      list.length(rebuilt_pending)
      |> expect.to_equal(list.length(batch.messages))
  }
  let wire_revisions =
    list.flat_map(list.zip(operations, prepared), fn(entry) {
      let #(message, #(expected, stored)) = entry
      let assert fluid_container.ChannelOperation(route, contents) =
        message.kind
      fluid_container.route_key(route) |> expect.to_equal(Ok("A/_C"))
      codec.decode_message_identity(
        json.to_string(contents),
        codec.DecodeContext(codec.Fluid310, compressor),
      )
      |> expect.to_equal(Ok(#(expected.originator, expected.revision)))
      let assert Ok(decoded) =
        codec.decode_message_with_schema(
          json.to_string(contents),
          codec.DecodeContext(codec.Fluid310, compressor),
          stored,
        )
      let assert [shared_change.DataChange(_)] = decoded.commit.changes
      let assert [shared_change.DataChange(_)] =
        shared_change.to_changes(expected.change)
      let encode_context =
        codec.EncodeContext(codec.Fluid310, compressor, Some(stored))
      let assert Ok(actual_encoded) =
        codec.encode_message(decoded, encode_context)
      let assert Ok(expected_encoded) =
        codec.encode_message(
          codec.TreeMessage(
            codec.WireCommit(
              expected.revision,
              expected.originator,
              shared_change.to_changes(expected.change),
              None,
            ),
            [],
          ),
          encode_context,
        )
      let assert Ok(actual_json) =
        json_ot.parse_json(json.to_string(actual_encoded))
      let assert Ok(expected_json) =
        json_ot.parse_json(json.to_string(expected_encoded))
      let assert Ok(wire_json) = json_ot.parse_json(json.to_string(contents))
      canonical_json.to_string(actual_json)
      |> expect.to_equal(canonical_json.to_string(expected_json))
      canonical_json.to_string(wire_json)
      |> expect.to_equal(canonical_json.to_string(actual_json))
      let assert Ok(decoded_change) =
        shared_change.from_changes(decoded.commit.changes)
      [
        decoded.commit.revision,
        ..shared_change.identity_revisions(decoded_change)
      ]
    })
  let #(reader, writer) =
    deliver_issue26_operations(reader, writer, reader.client_id, [resent])
  reader.in_flight |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) = dict.get(reader.channels, "A/_C")
  tree_kernel.history_view(tree).pending |> expect.to_equal([])
  runtime_core.tree_read(reader, "A/_C", ["title"])
  |> expect.to_equal(
    Ok(
      Some(
        tree_types.StringValue(case coalesced {
          False -> "local-first"
          True -> "local-last"
        }),
      ),
    ),
  )
  runtime_core.tree_read(reader, "A/_C", [])
  |> expect.to_equal(runtime_core.tree_read(writer, "A/_C", []))
  runtime_core.directory_has_subdirectory(reader, "A/dir", "/", "stale")
  |> expect.to_equal(False)
  runtime_core.directory_has_subdirectory(writer, "A/dir", "/", "stale")
  |> expect.to_equal(False)
  let assert Some(reader_compressor) = reader.compressor
  let assert Some(writer_compressor) = writer.compressor
  int.range(
    from: ids.first_gen_count,
    to: ids.first_gen_count + ids.count,
    with: Nil,
    run: fn(_, generation) {
      let assert Ok(op_id) = fluid_ids.op_id(-generation)
      let assert Ok(peer_id) =
        fluid_ids.from_op(writer_compressor, op_id, rebase_range.session_id)
      let assert Ok(stable) = fluid_ids.decompress(writer_compressor, peer_id)
      assert_issue26_identity_on_both(
        reader_compressor,
        writer_compressor,
        stable,
      )
    },
  )
  list.each(list.unique(wire_revisions), fn(revision) {
    assert_issue26_identity_on_both(
      reader_compressor,
      writer_compressor,
      revision,
    )
  })
  let assert Ok(#(reader, _, [follow_up])) =
    runtime_core.submit_tree_edits(reader, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("follow-up")),
    ])
  follow_up.client_sequence_number |> expect.to_equal(starting_csn + 1)
  let #(reader, writer) =
    deliver_issue26_operations(reader, writer, reader.client_id, [follow_up])
  reader.in_flight |> expect.to_equal([])
  runtime_core.tree_read(reader, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("follow-up"))))
  runtime_core.tree_read(reader, "A/_C", [])
  |> expect.to_equal(runtime_core.tree_read(writer, "A/_C", []))
}

fn deliver_issue26_operations(
  reader: runtime_core.Core,
  writer: runtime_core.Core,
  author: String,
  outbound: List(wire.OutboundOperation),
) -> #(runtime_core.Core, runtime_core.Core) {
  list.fold(outbound, #(reader, writer), fn(acc, outbound) {
    let #(reader, writer) = acc
    reader.last_seen_sequence_number
    |> expect.to_equal(writer.last_seen_sequence_number)
    let message =
      types.SequencedDocumentMessage(
        ..from_outbound(outbound),
        client_id: Some(author),
        sequence_number: reader.last_seen_sequence_number + 1,
      )
    let assert Ok(#(reader, _)) = runtime_core.handle_sequenced(reader, message)
    let assert Ok(#(writer, _)) = runtime_core.handle_sequenced(writer, message)
    #(reader, writer)
  })
}

fn assert_issue26_identity_on_both(
  reader: fluid_ids.Compressor,
  writer: fluid_ids.Compressor,
  stable: fluid_ids.StableId,
) -> Nil {
  let assert Ok(Some(reader_id)) = fluid_ids.recompress(reader, stable)
  let assert Ok(Some(writer_id)) = fluid_ids.recompress(writer, stable)
  fluid_ids.decompress(reader, reader_id) |> expect.to_equal(Ok(stable))
  fluid_ids.decompress(writer, writer_id) |> expect.to_equal(Ok(stable))
}

pub fn shared_tree_resubmit_allocates_in_original_batch_order_after_rebase_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(first, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("first")),
    ])
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(first, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("second")),
    ])
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Some(compressor) = pending.compressor
  let assert Ok(input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [remote] = input.operations
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let #(caught_up, _) =
    runtime_core.handle_sequenced(rejoined, remote) |> expect.to_be_ok
  let assert Ok(#(ready, [first_sent, second_sent])) =
    runtime_core.resubmit(runtime_core.go_live(caught_up))
  let assert [
    runtime_core.InFlightBatch(batch_id: first_id, ..),
    runtime_core.InFlightBatch(batch_id: second_id, ..),
  ] = pending.in_flight
  let assert [
    runtime_core.InFlightBatch(batch_id: first_rebuilt, ..),
    runtime_core.InFlightBatch(batch_id: second_rebuilt, ..),
  ] = ready.in_flight
  first_rebuilt |> expect.to_equal(first_id)
  second_rebuilt |> expect.to_equal(second_id)
  let first_ack =
    types.SequencedDocumentMessage(
      ..from_outbound(first_sent),
      client_id: Some("rejoined"),
      sequence_number: 4,
    )
  let #(after_first, _) =
    runtime_core.handle_sequenced(ready, first_ack) |> expect.to_be_ok
  let second_ack =
    types.SequencedDocumentMessage(
      ..from_outbound(second_sent),
      client_id: Some("rejoined"),
      sequence_number: 5,
    )
  let #(after_second, _) =
    runtime_core.handle_sequenced(after_first, second_ack) |> expect.to_be_ok
  after_second.in_flight |> expect.to_equal([])
}

pub fn shared_tree_resubmit_orders_allocations_after_repeated_rebases_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(first, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("local-one")),
    ])
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(first, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("local-two")),
    ])
  let assert [
    runtime_core.InFlightBatch(batch_id: first_id, ..),
    runtime_core.InFlightBatch(batch_id: second_id, ..),
  ] = pending.in_flight
  let assert #(recovered, _, [first_sent, second_sent]) =
    list.fold([1, 2, 3], #(pending, remote_writer_core(), []), fn(acc, round) {
      let #(reader, writer, _) = acc
      let assert Ok(#(writer, _, [remote_outbound])) =
        runtime_core.submit_tree_edits(writer, "A/_C", [
          tree_types.SetField(
            ["title"],
            tree_types.StringValue("remote-" <> int.to_string(round)),
          ),
        ])
      let remote =
        types.SequencedDocumentMessage(
          ..from_outbound(remote_outbound),
          sequence_number: 2 + round,
        )
      let #(writer, _) =
        runtime_core.handle_sequenced(writer, remote) |> expect.to_be_ok
      let assert Ok(rejoined) =
        runtime_core.adopt_reconnect(
          reader,
          runtime_fixture.connected(
            "reader-" <> int.to_string(round),
            [],
            2 + round,
          ),
        )
      let #(caught_up, _) =
        runtime_core.handle_sequenced(rejoined, remote) |> expect.to_be_ok
      let assert Ok(#(ready, [first_sent, second_sent])) =
        runtime_core.resubmit(runtime_core.go_live(caught_up))
      #(ready, writer, [first_sent, second_sent])
    })
  let assert [
    runtime_core.InFlightBatch(batch_id: first_rebuilt, ..),
    runtime_core.InFlightBatch(batch_id: second_rebuilt, ..),
  ] = recovered.in_flight
  first_rebuilt |> expect.to_equal(first_id)
  second_rebuilt |> expect.to_equal(second_id)
  let first_ack =
    types.SequencedDocumentMessage(
      ..from_outbound(first_sent),
      client_id: Some("reader-3"),
      sequence_number: 6,
    )
  let #(after_first, _) =
    runtime_core.handle_sequenced(recovered, first_ack) |> expect.to_be_ok
  let second_ack =
    types.SequencedDocumentMessage(
      ..from_outbound(second_sent),
      client_id: Some("reader-3"),
      sequence_number: 7,
    )
  let #(after_second, _) =
    runtime_core.handle_sequenced(after_first, second_ack) |> expect.to_be_ok
  after_second.in_flight |> expect.to_equal([])
}

pub fn shared_tree_resubmit_preserves_interleaved_map_submission_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(first, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("one")),
    ])
  let assert Ok(root) = runtime_core.root_channel_address(first)
  let assert Ok(#(second, _, [_])) =
    runtime_core.set(first, root, "extra", json.string("map"))
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(second, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("two")),
    ])
  let assert Ok(#(ready, outbounds)) =
    runtime_core.resubmit(
      runtime_core.adopt_reconnect(
        pending,
        runtime_fixture.connected(
          "rejoined",
          [],
          pending.last_seen_sequence_number,
        ),
      )
      |> expect.to_be_ok
      |> runtime_core.go_live,
    )
  list.length(outbounds) |> expect.to_equal(3)
  list.length(ready.in_flight) |> expect.to_equal(3)
  runtime_core.get(ready, root, "extra")
  |> expect.to_equal(Ok(json.string("map")))
}

pub fn shared_tree_reconnect_waits_for_old_leave_after_new_join_test() -> Nil {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("accepted")),
    ])
  let assert Ok(rejoined) =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected(
        "rejoined",
        [],
        pending.last_seen_sequence_number,
      ),
    )
  let joining =
    types.SequencedDocumentMessage(
      ..batch_message([]),
      message_type: "join",
      sequence_number: 3,
      data: Some("{\"clientId\":\"rejoined\",\"detail\":{}}"),
    )
  let #(joined, _) =
    runtime_core.handle_sequenced(rejoined, joining) |> expect.to_be_ok
  runtime_core.reconnect_ready(joined, 3) |> expect.to_equal(False)
  let old_ack =
    types.SequencedDocumentMessage(
      ..from_outbound(outbound),
      client_id: Some(pending.client_id),
      sequence_number: 4,
    )
  let #(acknowledged, _) =
    runtime_core.handle_sequenced(joined, old_ack) |> expect.to_be_ok
  runtime_core.reconnect_ready(acknowledged, 3) |> expect.to_equal(False)
  let leaving =
    types.SequencedDocumentMessage(
      ..batch_message([]),
      message_type: "leave",
      sequence_number: 5,
      data: Some(json.to_string(json.string(pending.client_id))),
    )
  let #(closed, _) =
    runtime_core.handle_sequenced(acknowledged, leaving) |> expect.to_be_ok
  runtime_core.reconnect_ready(closed, 3) |> expect.to_equal(True)
}

pub fn shared_tree_runtime_route_identity_test() -> Nil {
  fluid_container.route_key(fluid_container.Route("A", "root"))
  |> expect.to_equal(Ok("A/root"))
  fluid_container.route_key(fluid_container.Route("B", "root"))
  |> expect.to_equal(Ok("B/root"))
  let route = fluid_container.Route("A B", "root+value%")
  fluid_container.route_key(route)
  |> expect.to_equal(Ok("A%20B/root%2Bvalue%25"))
  fluid_container.route_from_path("/A%20B/root%2bvalue%25")
  |> expect.to_equal(Ok(route))
}

pub fn shared_tree_runtime_route_refuses_invalid_paths_test() -> Nil {
  list.each(
    [
      "root", "/root", "/A/root/child", "/A/..", "/A/%2f", "/A/%", "//A/root",
      "/A%2fB/root", "/A/a%2Fb", "/A/%3A", "/A/a%3ab",
    ],
    fn(path) { fluid_container.route_from_path(path) |> expect.to_be_error() },
  )
  fluid_container.route_key(fluid_container.Route("", "root"))
  |> expect.to_be_error()
  [fluid_container.Route("A/B", "root"), fluid_container.Route("A", "a:b")]
  |> list.each(fn(route) {
    fluid_container.route_key(route)
    |> expect.to_equal(
      Error(fluid_container.InvalidRoute("route", "invalid path component")),
    )
  })
  Nil
}

fn map_seed(datastore: String) -> runtime_core.ChannelSeed {
  runtime_core.ChannelSeed(
    fluid_container.Route(datastore, "root"),
    json.object([
      #("type", json.string(channel.fluid_type_to_string(channel.MapChannel))),
      #("snapshotFormatVersion", json.string("0.2")),
      #("packageVersion", json.string("3.1.0")),
    ]),
    channel.MapSnapshot([]),
  )
}

fn seed_input() -> runtime_core.BootstrapSeedInput {
  runtime_core.BootstrapSeedInput(
    profile: runtime_core.RoutedSeed,
    sequence_number: 0,
    minimum_sequence_number: 0,
    members: [],
    datastores: [
      runtime_core.DatastoreSeed("A", ["test"]),
      runtime_core.DatastoreSeed("B", ["test"]),
    ],
    aliases: [#("root", "A")],
    channels: [map_seed("A"), map_seed("B")],
    bootstrap_map: fluid_container.Route("A", "root"),
    compressor: None,
    tree_views: [],
  )
}

fn core_from(input: runtime_core.BootstrapSeedInput) -> runtime_core.Core {
  let assert Ok(seed) = runtime_core.bootstrap_seed(input)
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("reader", [], 0),
      seed,
    )
  core
}

fn batch_message(
  kinds: List(fluid_container.MessageKind),
) -> types.SequencedDocumentMessage(dynamic.Dynamic) {
  let assert Ok(encoded) =
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      True,
      None,
      list.index_map(kinds, fn(kind, index) {
        fluid_container.ContainerMessage(kind, index, None)
      }),
    ))
  let assert Ok(contents) = json.parse(json.to_string(encoded), decode.dynamic)
  types.SequencedDocumentMessage(
    client_id: option.Some("writer"),
    sequence_number: 1,
    minimum_sequence_number: 0,
    client_sequence_number: 1,
    reference_sequence_number: 0,
    message_type: "op",
    contents: contents,
    metadata: None,
    server_metadata: None,
    origin: None,
    traces: None,
    timestamp: 0,
    data: None,
  )
}

fn captured_container_message(id: String) -> fluid_container.MessageKind {
  let assert Ok(fixture) = fixtures.load("container-foundations")
  let assert Ok(cases) =
    json.parse(
      json.to_string(fixture.input),
      decode.at(
        ["decodeCases"],
        decode.list({
          use id <- decode.field("id", decode.string)
          use contents <- decode.field("contents", wire.json_value_decoder())
          decode.success(#(id, contents))
        }),
      ),
    )
  let assert Ok(contents) = list.key_find(cases, id)
  let assert Ok(batch) = fluid_container.decode(contents, None)
  let assert [message] = batch.messages
  message.kind
}

pub fn shared_tree_runtime_datastore_attach_registers_channels_atomically_test() -> Nil {
  let input = seed_input()
  let core =
    core_from(
      runtime_core.BootstrapSeedInput(
        ..input,
        datastores: [runtime_core.DatastoreSeed("A", ["test"])],
        channels: [map_seed("A")],
      ),
    )
  let message =
    batch_message([
      captured_container_message("datastore-attach"),
      captured_container_message("datastore-alias"),
      fluid_container.ChannelOperation(
        fluid_container.Route("B", "root"),
        wire_op.encode_map_operation(map_kernel.Set("name", json.string("B"))),
      ),
    ])
  let assert Ok(#(next, ingested)) =
    runtime_core.handle_sequenced(core, message)
  next.last_seen_sequence_number |> expect.to_equal(1)
  runtime_core.get(next, "B/root", "name")
  |> expect.to_equal(Ok(json.string("B")))
  runtime_core.get(next, "A/root", "name") |> expect.to_equal(Error(Nil))
  runtime_core.resolve_handle_address(
    next,
    handle.encode_handle("secondary/root"),
  )
  |> expect.to_equal(Ok("B/root"))
  runtime_core.root_channel_address(next) |> expect.to_equal(Ok("A/root"))
  list.map(ingested.events, fn(entry) { entry.0 })
  |> expect.to_equal(["B/root"])
  dict.get(next.routing.datastores, "B")
  |> expect.to_equal(Ok(["org.watershed.shared-tree.m1.bootstrap"]))
  dict.has_key(next.routing.channel_attributes, "B/root") |> expect.to_be_true()
  runtime_core.handle_sequenced(
    next,
    types.SequencedDocumentMessage(..message, sequence_number: 2),
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_bad_last_child_does_not_publish_prefix_test() -> Nil {
  let core = core_from(seed_input())
  let write =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "root"),
      wire_op.encode_map_operation(map_kernel.Set("name", json.string("A"))),
    )
  let bad =
    fluid_container.ChannelOperation(
      fluid_container.Route("missing", "root"),
      wire_op.encode_map_operation(map_kernel.Clear),
    )
  runtime_core.handle_sequenced(core, batch_message([write, bad]))
  |> expect.to_be_error()
  core.last_seen_sequence_number |> expect.to_equal(0)
  runtime_core.get(core, "A/root", "name") |> expect.to_equal(Error(Nil))
  let assert Ok(#(next, _)) =
    runtime_core.handle_sequenced(core, batch_message([write]))
  runtime_core.get(next, "A/root", "name")
  |> expect.to_equal(Ok(json.string("A")))
}

pub fn shared_tree_runtime_refuses_attach_to_unknown_datastore_test() -> Nil {
  let core = core_from(seed_input())
  let assert Ok(encoded) =
    wire_op.encode_attach("missing/child", channel.MapSnapshot([]))
  let assert Ok(batch) = fluid_container.decode(encoded, None)
  runtime_core.handle_sequenced(
    core,
    batch_message(list.map(batch.messages, fn(message) { message.kind })),
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_alias_cannot_hide_datastore_identity_test() -> Nil {
  let input = seed_input()
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, aliases: [#("A", "B")]),
  )
  |> expect.to_be_error()
  let core = core_from(input)
  let assert Ok(#(next, _)) =
    runtime_core.handle_sequenced(
      core,
      batch_message([fluid_container.DatastoreAlias("B", "A")]),
    )
  runtime_core.resolve_handle_address(next, handle.encode_handle("A/root"))
  |> expect.to_equal(Ok("A/root"))
  dict.has_key(next.routing.aliases, "A") |> expect.to_be_false()
  next.last_seen_sequence_number |> expect.to_equal(1)
  Nil
}

pub fn shared_tree_runtime_alias_race_preserves_first_sequenced_claim_test() {
  let assert Ok(#(next, _)) =
    runtime_core.handle_sequenced(
      core_from(seed_input()),
      batch_message([
        fluid_container.DatastoreAlias("A", "chosen"),
        fluid_container.DatastoreAlias("B", "chosen"),
      ]),
    )
  runtime_core.resolve_handle_address(next, handle.encode_handle("chosen/root"))
  |> expect.to_equal(Ok("A/root"))
}

pub fn shared_tree_runtime_unknown_alias_target_does_not_poison_replay_test() {
  let assert Ok(#(next, _)) =
    runtime_core.handle_sequenced(
      core_from(seed_input()),
      batch_message([
        fluid_container.DatastoreAlias("missing", "chosen"),
        fluid_container.DatastoreAlias("B", "chosen"),
      ]),
    )
  runtime_core.resolve_handle_address(next, handle.encode_handle("chosen/root"))
  |> expect.to_equal(Ok("B/root"))
  Nil
}

pub fn shared_tree_runtime_alias_claim_publishes_its_datastore_graph_test() {
  let initial = map_core()
  let core =
    runtime_core.create_detached_data_store(initial, "B") |> expect.to_be_ok()
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "B/root", "value", json.string("published"))
  let assert Ok(#(queued, [outbound], None)) =
    runtime_core.try_set_alias(core, "B", "public")
  dict.get(queued.bindings, "A/root")
  |> expect.to_equal(dict.get(initial.bindings, "A/root"))
  runtime_core.resolve_handle_address(
    queued,
    handle.encode_handle("public/root"),
  )
  |> expect.to_be_error()
  let batch =
    fluid_container.decode(outbound.contents, outbound.metadata)
    |> expect.to_be_ok()
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), _, _),
    fluid_container.ContainerMessage(
      fluid_container.DatastoreAttach("B", _),
      _,
      _,
    ),
    fluid_container.ContainerMessage(
      fluid_container.DatastoreAlias("B", "public"),
      _,
      _,
    ),
  ] = batch.messages
  let message = map_message(queued, outbound, 1)
  let assert Ok(#(acked, ingested)) =
    runtime_core.handle_sequenced(queued, message)
  ingested.runtime_events
  |> expect.to_equal([
    runtime_core.AliasSettled("B", "public", container.AliasSuccess),
  ])
  acked.in_flight |> expect.to_equal([])
  let peer = map_core_for("peer", "40000000-0000-4000-8000-000000000004")
  let assert Ok(#(peer, _)) = runtime_core.handle_sequenced(peer, message)
  runtime_core.resolve_handle_address(peer, handle.encode_handle("public/root"))
  |> expect.to_equal(Ok("B/root"))
  runtime_core.get(peer, "B/root", "value")
  |> expect.to_equal(Ok(json.string("published")))
  let assert Ok(#(_, [], Some(container.AliasSuccess))) =
    runtime_core.try_set_alias(acked, "B", "public")
  let assert Ok(#(_, [], Some(container.AlreadyAliased))) =
    runtime_core.try_set_alias(acked, "B", "different")
  Nil
}

pub fn shared_tree_runtime_alias_claim_reports_its_own_race_outcome_test() {
  let first =
    runtime_core.create_detached_data_store(map_core(), "B")
    |> expect.to_be_ok()
  let second =
    map_core_for("peer", "40000000-0000-4000-8000-000000000004")
    |> runtime_core.create_detached_data_store("C")
    |> expect.to_be_ok()
  let assert Ok(#(first, [first_op], None)) =
    runtime_core.try_set_alias(first, "B", "public")
  let assert Ok(#(second, [second_op], None)) =
    runtime_core.try_set_alias(second, "C", "public")
  let first_message = map_message(first, first_op, 1)
  let assert Ok(#(second, _)) =
    runtime_core.handle_sequenced(second, first_message)
  let assert Ok(#(second, ingested)) =
    runtime_core.handle_sequenced(second, map_message(second, second_op, 2))
  ingested.runtime_events
  |> expect.to_equal([
    runtime_core.AliasSettled("C", "public", container.AliasConflict),
  ])
  runtime_core.resolve_handle_address(
    second,
    handle.encode_handle("public/root"),
  )
  |> expect.to_equal(Ok("B/root"))
  second.in_flight |> expect.to_equal([])
  let assert Ok(#(_, [_], None)) =
    runtime_core.try_set_alias(second, "C", "retry")
  Nil
}

pub fn shared_tree_runtime_pending_alias_calls_share_one_submission_test() {
  let initial =
    runtime_core.create_detached_data_store(map_core(), "B")
    |> expect.to_be_ok()
  let assert Ok(#(queued, [_], None)) =
    runtime_core.try_set_alias(initial, "B", "public")
  let assert Ok(#(same, [], None)) =
    runtime_core.try_set_alias(queued, "B", "public")
  same |> expect.to_equal(queued)
  let other =
    runtime_core.create_detached_data_store(queued, "C")
    |> expect.to_be_ok()
  let assert Ok(#(refused, [], Some(container.AliasConflict))) =
    runtime_core.try_set_alias(other, "C", "public")
  refused |> expect.to_equal(other)
}

pub fn shared_tree_runtime_alias_rejects_invalid_names_before_publication_test() {
  let core =
    runtime_core.create_detached_data_store(map_core(), "B")
    |> expect.to_be_ok()
  list.each(["", "bad/name"], fn(alias) {
    runtime_core.try_set_alias(core, "B", alias) |> expect.to_be_error()
  })
  runtime_core.try_set_alias(core, "missing", "public") |> expect.to_be_error()
  core.in_flight |> expect.to_equal([])
  dict.has_key(core.local_datastores, "B") |> expect.to_be_true()
}

pub fn shared_tree_runtime_alias_reconnect_waits_for_old_session_close_test() {
  let core =
    runtime_core.create_detached_data_store(map_core(), "B")
    |> expect.to_be_ok()
  let assert Ok(#(pending, [outbound], None)) =
    runtime_core.try_set_alias(core, "B", "public")
  let rejoined =
    runtime_core.adopt_reconnect(
      pending,
      runtime_fixture.connected("fresh", [], 0),
    )
    |> expect.to_be_ok()
  let assert Ok(#(joined, _)) =
    runtime_core.handle_sequenced(
      rejoined,
      types.SequencedDocumentMessage(
        ..batch_message([]),
        message_type: "join",
        sequence_number: 1,
        data: Some("{\"clientId\":\"fresh\",\"detail\":{}}"),
      ),
    )
  runtime_core.reconnect_ready(joined, 1) |> expect.to_be_false()
  let assert Ok(#(acked, receipt)) =
    runtime_core.handle_sequenced(joined, map_message(pending, outbound, 2))
  receipt.runtime_events
  |> expect.to_equal([
    runtime_core.AliasSettled("B", "public", container.AliasSuccess),
  ])
  runtime_core.reconnect_ready(acked, 1) |> expect.to_be_false()
  let assert Ok(#(closed, _)) =
    runtime_core.handle_sequenced(
      acked,
      types.SequencedDocumentMessage(
        ..batch_message([]),
        message_type: "leave",
        sequence_number: 3,
        data: Some(json.to_string(json.string(pending.client_id))),
      ),
    )
  runtime_core.reconnect_ready(closed, 1) |> expect.to_be_true()
  let assert Ok(#(_, [])) = runtime_core.resubmit(runtime_core.go_live(closed))
  Nil
}

pub fn shared_tree_runtime_alias_summary_marks_target_as_root_test() {
  let summary =
    fluid_document.initial_tree(
      identifier_fixture.full_stored(),
      Some(
        identifier_fixture.full_root(
          identifier_fixture.point("child", "child"),
          [],
          [],
          [],
        ),
      ),
      fluid_ids.session_id(peer_session) |> expect.to_be_ok(),
      fluid_ids.stable_id("90000000-0000-4000-8000-000000000009")
        |> expect.to_be_ok(),
    )
    |> expect.to_be_ok()
  let assert runtime_core.Complete(core) =
    runtime_core.bootstrap_document(
      runtime_fixture.connected("reader", [], 0),
      summary,
    )
    |> expect.to_be_ok()
  let core =
    runtime_core.create_detached_data_store(core, "B")
    |> expect.to_be_ok()
  let assert Ok(#(pending, [outbound], None)) =
    runtime_core.try_set_alias(core, "B", "public")
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(pending, map_message(pending, outbound, 1))
  let captured = runtime_core.capture_summary(core) |> expect.to_be_ok()
  fluid_document.aliases(captured)
  |> expect.to_equal([#("root", "A"), #("public", "B")])
  let store =
    fluid_document.datastores(captured)
    |> list.find(fn(store) { store.id == "B" })
    |> expect.to_be_ok()
  json.parse(
    json.to_string(store.component),
    decode.at(["isRootDataStore"], decode.bool),
  )
  |> expect.to_equal(Ok(True))
}

pub fn shared_tree_runtime_alias_only_claim_and_failed_retry_resubmit_test() {
  let _ =
    list.fold(
      [#("root", container.AliasConflict), #("public", container.AliasSuccess)],
      map_core(),
      fn(core, attempt) {
        let #(alias, outcome) = attempt
        let assert Ok(#(pending, [_], None)) =
          runtime_core.try_set_alias(core, "A", alias)
        let rejoined =
          runtime_core.adopt_reconnect(
            pending,
            runtime_fixture.connected(
              "fresh-" <> alias,
              [],
              pending.last_seen_sequence_number,
            ),
          )
          |> expect.to_be_ok()
          |> runtime_core.go_live()
        let assert Ok(#(restamped, [outbound])) =
          runtime_core.resubmit(rejoined)
        let batch =
          fluid_container.decode(outbound.contents, outbound.metadata)
          |> expect.to_be_ok()
        batch.grouped |> expect.to_be_false()
        list.map(batch.messages, fn(message) { message.kind })
        |> expect.to_equal([fluid_container.DatastoreAlias("A", alias)])
        let assert Ok(#(acked, receipt)) =
          runtime_core.handle_sequenced(
            restamped,
            map_message(
              restamped,
              outbound,
              restamped.last_seen_sequence_number + 1,
            ),
          )
        receipt.runtime_events
        |> expect.to_equal([runtime_core.AliasSettled("A", alias, outcome)])
        acked.in_flight |> expect.to_equal([])
        acked
      },
    )
  Nil
}

pub fn shared_tree_runtime_alias_dependencies_attach_actual_route_test() -> Nil {
  let core = core_from(seed_input())
  let assert Ok(core) =
    runtime_core.create_detached(core, "A/child", channel.InitMap)
  dict.has_key(core.routing.channel_attributes, "A/child")
  |> expect.to_be_true()
  let assert Ok(#(next, _, [attach, _])) =
    runtime_core.set(
      core,
      "A/root",
      "child",
      handle.encode_handle("root/child"),
    )
  let assert Ok(batch) =
    fluid_container.decode(attach.contents, attach.metadata)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelAttach(fluid_container.Route("A", "child"), _, _),
      _,
      _,
    ),
  ] = batch.messages
  dict.has_key(next.channels, "A/child") |> expect.to_be_true()
  dict.has_key(next.detached, "A/child") |> expect.to_be_false()
}

pub fn shared_tree_runtime_rejects_malformed_group_boundary_test() {
  let first =
    json.object([
      #("batch", json.bool(True)),
      #("batchId", json.string("group")),
    ])
  let assert Ok(contents) =
    fluid_container.encode_batch(
      fluid_container.DecodedBatch(
        True,
        Some(
          json.object([
            #("batchId", json.string("group")),
            #("groupedOpCount", json.int(2)),
          ]),
        ),
        [
          fluid_container.ContainerMessage(
            fluid_container.DatastoreAlias("A", "alias1"),
            0,
            Some(first),
          ),
          fluid_container.ContainerMessage(
            fluid_container.DatastoreAlias("A", "alias2"),
            1,
            None,
          ),
        ],
      ),
    )
  let assert Ok(batch) =
    fluid_container.decode(
      contents,
      Some(
        json.object([
          #("batchId", json.string("group")),
          #("groupedOpCount", json.int(2)),
        ]),
      ),
    )
  fluid_container.validate_profile_batch(batch)
  |> expect.to_equal(
    Error(fluid_container.MalformedMessage(
      "groupedBatch",
      "missing final batch marker",
    )),
  )
}

pub fn shared_tree_runtime_rejects_unfinished_outer_boundary_test() {
  let assert Ok(contents) =
    fluid_container.encode(fluid_container.DatastoreAlias("A", "alias"))
  let assert Ok(batch) =
    fluid_container.decode(
      contents,
      Some(json.object([#("batch", json.bool(True))])),
    )
  fluid_container.validate_profile_batch(batch)
  |> expect.to_equal(
    Error(fluid_container.MalformedMessage(
      "batch",
      "ungrouped batch boundary is not supported",
    )),
  )
}

pub fn shared_tree_runtime_relative_handle_cannot_cross_datastores_test() -> Nil {
  let core = core_from(seed_input())
  let assert Ok(core) =
    runtime_core.create_detached(core, "A/child", channel.InitMap)
  let assert Ok(core) =
    runtime_core.create_detached(core, "B/child", channel.InitMap)
  let relative =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("child")),
    ])
  let assert Ok(#(core, _, _)) =
    runtime_core.set(core, "B/root", "child", relative)
  let assert Ok(value) = runtime_core.get(core, "B/root", "child")
  case runtime_core.resolve_handle_address(core, value) {
    Ok(address) -> address |> expect.to_equal("B/child")
    Error(_) -> Nil
  }
  let assert Ok(bound) =
    runtime_core.bind_handle(core, handle.encode_handle("B/root"), value)
  runtime_core.resolve_handle_address(core, bound)
  |> expect.to_equal(Ok("B/child"))
  runtime_core.bind_handle(core, handle.encode_handle("missing/root"), value)
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_native_seed_requires_native_root_test() -> Nil {
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(
      ..seed_input(),
      profile: runtime_core.NativeMapSeed,
    ),
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_seed_checks_registry_test() -> Nil {
  let input = seed_input()
  runtime_core.bootstrap_seed(input) |> expect.to_be_ok()
  list.each(
    [
      runtime_core.BootstrapSeedInput(..input, channels: [map_seed("B")]),
      runtime_core.BootstrapSeedInput(..input, channels: [
        map_seed("A"),
        map_seed("A"),
      ]),
      runtime_core.BootstrapSeedInput(..input, aliases: [
        #("root", "A"),
        #("root", "B"),
      ]),
      runtime_core.BootstrapSeedInput(..input, aliases: [#("root", "missing")]),
      runtime_core.BootstrapSeedInput(..input, aliases: [#("..", "A")]),
      runtime_core.BootstrapSeedInput(..input, datastores: [
        runtime_core.DatastoreSeed("..", ["test"]),
        ..input.datastores
      ]),
      runtime_core.BootstrapSeedInput(..input, minimum_sequence_number: 1),
      runtime_core.BootstrapSeedInput(..input, channels: [
        runtime_core.ChannelSeed(
          ..map_seed("A"),
          snapshot: channel.CounterSnapshot(0),
        ),
      ]),
    ],
    fn(invalid) { runtime_core.bootstrap_seed(invalid) |> expect.to_be_error() },
  )
}

pub fn shared_tree_runtime_seed_rejects_missing_channel_versions_test() -> Nil {
  let input = seed_input()
  let invalid =
    runtime_core.ChannelSeed(
      ..map_seed("A"),
      attributes: json.object([
        #("type", json.string(channel.fluid_type_to_string(channel.MapChannel))),
      ]),
    )
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, channels: [
      invalid,
      map_seed("B"),
    ]),
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_map_header_reads_plain_values_test() -> Nil {
  let header =
    json.object([
      #("blobs", json.preprocessed_array([])),
      #(
        "content",
        json.object([
          #(
            "tree",
            json.object([
              #("type", json.string("Plain")),
              #("value", json.string("value")),
            ]),
          ),
        ]),
      ),
    ])
  wire_op.decode_map_header(header)
  |> expect.to_equal(Ok([#("tree", json.string("value"))]))
  wire_op.decode_map_header(json.object([])) |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_map_attach_keeps_insertion_order_test() -> Nil {
  let snapshot =
    channel.MapSnapshot([
      #("z", json.int(1)),
      #("10", json.int(10)),
      #("2", json.int(2)),
      #("a:quoted\"", json.object([#("nested", json.string("comma,colon:"))])),
      #("a", json.int(2)),
      #("\u{0301}:,", json.string("\\\",:{}[]")),
    ])
  let assert Ok(encoded) = wire_op.encode_attach("A/child", snapshot)
  let assert Ok(contents) = json.parse(json.to_string(encoded), decode.dynamic)
  let assert Ok(wire_op.AttachOperation("A/child", decoded)) =
    wire_op.decode_operation_contents(contents)
  channel.same_snapshot(snapshot, decoded) |> expect.to_be_true()
}

pub fn shared_tree_runtime_map_header_uses_javascript_property_order_test() -> Nil {
  let assert Ok(entries) =
    wire_op.decode_map_header_string(
      "{\"blobs\":[],\"content\":{\"z\":{\"type\":\"Plain\",\"value\":0},\"10\":{\"type\":\"Plain\",\"value\":10},\"2\":{\"type\":\"Plain\",\"value\":2},\"01\":{\"type\":\"Plain\",\"value\":1},\"4294967295\":{\"type\":\"Plain\",\"value\":3}}}",
    )
  list.map(entries, fn(entry) { entry.0 })
  |> expect.to_equal(["2", "10", "z", "01", "4294967295"])
}

pub fn shared_tree_runtime_map_header_refuses_duplicate_members_test() -> Nil {
  list.each(
    [
      "{\"blobs\":[],\"content\":{\"a\":{\"type\":\"Plain\",\"value\":0},\"a\":{\"type\":\"Plain\",\"value\":1}}}",
      "{\"blobs\":[],\"content\":{},\"content\":{}}",
    ],
    fn(raw) { wire_op.decode_map_header_string(raw) |> expect.to_be_error() },
  )
}

pub fn shared_tree_runtime_socket_refuses_outer_compression_test() -> Nil {
  json.parse(
    "{\"clientId\":\"writer\",\"sequenceNumber\":1,\"minimumSequenceNumber\":0,\"clientSequenceNumber\":1,\"referenceSequenceNumber\":0,\"type\":\"op\",\"contents\":{},\"timestamp\":0,\"compression\":\"lz4\"}",
    socket.sequenced_document_message_decoder(),
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_seed_refuses_unknown_native_channel_version_test() -> Nil {
  let input = seed_input()
  let counter =
    runtime_core.ChannelSeed(
      fluid_container.Route("B", "counter"),
      json.object([
        #("type", json.string("org.watershed/counter")),
        #("snapshotFormatVersion", json.string("99")),
        #("packageVersion", json.string("1")),
      ]),
      channel.CounterSnapshot(0),
    )
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, channels: [map_seed("A"), counter]),
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_map_type_matches_upstream_test() -> Nil {
  channel.fluid_type_to_string(channel.MapChannel)
  |> expect.to_equal("https://graph.microsoft.com/types/map")
  channel.fluid_string_to_type("https://graph.microsoft.com/types/map")
  |> expect.to_equal(Ok(channel.MapChannel))
  channel.fluid_type_to_string(channel.CounterChannel)
  |> expect.to_equal("org.watershed/counter")
  channel.fluid_string_to_type("org.watershed/counter")
  |> expect.to_equal(Ok(channel.CounterChannel))
  channel.fluid_string_to_type("org.watershed/map") |> expect.to_be_error()
  channel.fluid_string_to_type("map") |> expect.to_be_error()
  channel.type_to_string(channel.MapChannel) |> expect.to_equal("map")
  Nil
}

pub fn shared_tree_runtime_writes_keep_datastore_routes_test() -> Nil {
  let assert Ok(seed) = runtime_core.bootstrap_seed(seed_input())
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("peer", [], 0),
      seed,
    )
  let assert Ok(#(next, _, [outbound])) =
    runtime_core.set(core, "B/root", "name", json.string("B"))
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("B", "root"), _),
      0,
      _,
    ),
  ] = batch.messages
  runtime_core.has_channel(next, "A/root") |> expect.to_be_true()
  runtime_core.has_channel(next, "B/root") |> expect.to_be_true()
  fluid_container.decode(
    json.object([
      #("address", json.string("B/root")),
      #("contents", json.object([#("type", json.string("clear"))])),
    ]),
    None,
  )
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_seed_preserves_routes_without_phantom_root_test() -> Nil {
  let assert Ok(seed) = runtime_core.bootstrap_seed(seed_input())
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("peer", [], 0),
      seed,
    )
  runtime_core.root_channel_address(core) |> expect.to_equal(Ok("A/root"))
  runtime_core.has_channel(core, "A/root") |> expect.to_be_true()
  runtime_core.has_channel(core, "B/root") |> expect.to_be_true()
  runtime_core.has_channel(core, "root") |> expect.to_be_false()
  runtime_core.has_channel(core, "watershed/root") |> expect.to_be_false()
}

pub fn shared_tree_runtime_relative_dependencies_stay_in_datastore_test() -> Nil {
  let assert Ok(seed) = runtime_core.bootstrap_seed(seed_input())
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("writer", [], 0),
      seed,
    )
  let assert Ok(core) =
    runtime_core.create_detached(core, "B/child", channel.InitMap)
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("child")),
    ])
  let assert Ok(#(core, _, [attach, write])) =
    runtime_core.set(core, "B/root", "child", marker)
  let assert Ok(batch) =
    fluid_container.decode(attach.contents, attach.metadata)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelAttach(fluid_container.Route("B", "child"), _, _),
      0,
      _,
    ),
  ] = batch.messages
  let assert Ok(_) = runtime_core.get(core, "B/root", "child")
  runtime_core.get(core, "A/root", "child") |> expect.to_equal(Error(Nil))
  let assert Ok(peer) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("reader", [], 0),
      seed,
    )
  let assert runtime_core.Complete(peer) = peer
  let assert Ok(write_batch) =
    fluid_container.decode(write.contents, write.metadata)
  let assert [write_message] = write_batch.messages
  let assert Ok(group) =
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      True,
      None,
      list.append(batch.messages, [
        fluid_container.ContainerMessage(..write_message, index_in_batch: 1),
      ]),
    ))
  let assert Ok(contents) = json.parse(json.to_string(group), decode.dynamic)
  let message =
    types.SequencedDocumentMessage(
      client_id: option.Some("writer"),
      sequence_number: 1,
      minimum_sequence_number: 0,
      client_sequence_number: 1,
      reference_sequence_number: 0,
      message_type: "op",
      contents: contents,
      metadata: None,
      server_metadata: None,
      origin: None,
      traces: None,
      timestamp: 0,
      data: None,
    )
  let assert Ok(#(peer, _)) = runtime_core.handle_sequenced(peer, message)
  runtime_core.has_channel(peer, "B/child") |> expect.to_be_true()
  runtime_core.get(peer, "B/root", "child") |> expect.to_be_ok()
  Nil
}

pub fn shared_tree_runtime_seed_does_not_skip_checkpoint_prefix_test() -> Nil {
  let assert Ok(seed) = runtime_core.bootstrap_seed(seed_input())
  let assert Ok(runtime_core.MissingPrefix(core, 2, 0, 2)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("peer", [], 2),
      seed,
    )
  core.last_seen_sequence_number |> expect.to_equal(0)
}

pub fn shared_tree_runtime_seed_native_map_is_explicit_test() -> Nil {
  let input = seed_input()
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, channels: []),
  )
  |> expect.to_be_error()
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(
      ..input,
      profile: runtime_core.NativeMapSeed,
      datastores: [runtime_core.DatastoreSeed("watershed", ["org.watershed"])],
      aliases: [#("root", "watershed")],
      bootstrap_map: fluid_container.Route("watershed", "root"),
      channels: [],
    ),
  )
  |> expect.to_be_ok()
  Nil
}

pub fn shared_tree_runtime_native_bootstrap_has_canonical_root_test() -> Nil {
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap(
      runtime_fixture.connected("native", [], 0),
      summary: None,
    )
  runtime_core.root_channel_address(core)
  |> expect.to_equal(Ok("watershed/root"))
  runtime_core.has_channel(core, "watershed/root") |> expect.to_be_true()
  runtime_core.has_channel(core, "root") |> expect.to_be_false()
}

pub fn shared_tree_runtime_fixture_reads_empty_trunk_and_prefix_test() -> Nil {
  let assert Ok(session) = fluid_ids.session_id(peer_session)
  list.each(["bootstrap-map-handles", "batched-commits"], fn(name) {
    let assert Ok(fixture) = fixtures.load(name)
    let assert Ok(input) = runtime_fixture.read(fixture.input, session)
    input.sequence_number |> expect.to_equal(0)
    input.minimum_sequence_number |> expect.to_equal(0)
    input.tree.history.trunk |> expect.to_equal([])
    input.tree.history.branches |> expect.to_equal([])
    let assert Ok([#("tree", value)]) =
      wire_op.decode_map_header(input.map_header)
    let assert Ok(path) =
      json.parse(json.to_string(value), decode.at(["url"], decode.string))
    fluid_container.route_from_path(path)
    |> expect.to_equal(Ok(fluid_container.Route("A", "_C")))
    list.map(input.prefix, fn(message) { message.sequence_number })
    |> expect.to_equal([1, 2])
    list.map(input.prefix, fn(message) { message.message_type })
    |> expect.to_equal(["join", "join"])
  })
}

pub fn shared_tree_runtime_routed_seed_restores_tree_with_document_session_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  runtime_core.root_channel_address(core) |> expect.to_equal(Ok("A/root"))
  runtime_core.has_channel(core, "A/_C") |> expect.to_equal(True)
  let assert Ok(channel.TreeState(state)) = dict.get(core.channels, "A/_C")
  let assert Some(compressor) = core.compressor
  let #(_, unsubmitted) = fluid_ids.take_unfinalized_range(compressor)
  unsubmitted |> expect.to_equal(None)
  tree_kernel.history_view(state).sequenced.trunk |> expect.to_equal([])
  Nil
}

pub fn seeded_runtime_preserves_saved_local_compressor_identity_test() {
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert Some(compressor) = input.compressor
  let assert Ok(#(saved, _)) = fluid_ids.generate(compressor)
  let assert Ok(seed) =
    runtime_core.bootstrap_seed(
      runtime_core.BootstrapSeedInput(..input, compressor: Some(saved)),
    )
  let assert Ok(prepared) =
    runtime_core.prepare_seed(seed, fn() {
      panic as "saved local state must not create another session"
    })
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("reader", [], 0),
      prepared,
    )
  let assert Some(loaded) = core.compressor
  fluid_ids.local_session(loaded)
  |> expect.to_equal(fluid_ids.local_session(saved))
}

pub fn seeded_runtime_rejects_missing_and_wrong_kind_roots_test() {
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [_, tree] = input.channels
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, channels: [tree]),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed("bootstrap map is not registered")),
  )
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(
      ..input,
      bootstrap_map: fluid_container.Route("A", "_C"),
    ),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed("bootstrap route is not a map")),
  )
}

pub fn shared_tree_runtime_rejects_native_tree_creation_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(channel.TreeState(state)) = dict.get(core.channels, "A/_C")
  runtime_core.create_detached(core, "A/other", channel.InitTree(state))
  |> expect.to_equal(
    Error(
      runtime_core.ChannelBoundaryFailed(channel.UnsupportedTreeOperation(
        "native tree creation is not supported",
      )),
    ),
  )
}

pub fn shared_tree_runtime_seed_requires_tree_context_and_unique_view_test() {
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [view] = input.tree_views
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, compressor: None),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed(
      "tree seed requires a document compressor",
    )),
  )
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, tree_views: []),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed("tree channel has no matching view")),
  )
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, tree_views: [view, view]),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed("tree channel has duplicate views")),
  )
  let unmatched =
    runtime_core.TreeViewSeed(
      fluid_container.Route("A", "other"),
      view.view_id,
      view.view,
    )
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, tree_views: [view, unmatched]),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed("unmatched tree view")),
  )
}

pub fn shared_tree_runtime_seed_accepts_view_mismatch_and_rejects_sequence_mismatch_test() {
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [view] = input.tree_views
  let assert Ok(incompatible) =
    tree_schema.view_from_string(
      "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"Root\":{\"kind\":{\"object\":{\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}",
    )
  let mismatch =
    runtime_core.TreeViewSeed(view.route, view.view_id, incompatible)
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, tree_views: [mismatch]),
  )
  |> expect.to_be_ok()
  runtime_core.bootstrap_seed(
    runtime_core.BootstrapSeedInput(..input, sequence_number: 1),
  )
  |> expect.to_equal(
    Error(runtime_core.BadBootstrapSeed(
      "tree history does not match the document sequence point",
    )),
  )
}

pub fn shared_tree_runtime_remote_upgrade_emits_only_schema_event_test() -> Nil {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let address = "A/_C"
  let view = upgraded_view(writer, address, "Optional")
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_upgrade(writer, address, view)
  let #(updated, ingested) =
    runtime_core.handle_sequenced(reader, from_outbound(outbound))
    |> expect.to_be_ok()
  let assert [
    #(_, channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False)),
    #(_, channel.TreeEvent(tree_kernel.SchemaChanged(False))),
  ] = ingested.events
  let assert Ok(#(input, _)) = runtime_fixture.routed_seed_input()
  let assert [initial] = input.tree_views
  runtime_core.tree_compatibility(updated, address, initial.view)
  |> expect.to_equal(Ok(tree_schema.Compatibility(False, False, False)))
  runtime_core.tree_read_view(updated, address, initial.view, ["title"])
  |> expect.to_be_error()
  runtime_core.get(updated, "A/root", "tree") |> expect.to_be_ok()
  Nil
}

pub fn shared_tree_runtime_socket_normalizes_string_contents_test() -> Nil {
  let assert Ok(session) = fluid_ids.session_id(peer_session)
  let assert Ok(fixture) = fixtures.load("bootstrap-map-handles")
  let assert Ok(input) = runtime_fixture.read(fixture.input, session)
  let assert [first, ..] = input.operations
  let assert Ok(decoded) = socket.container_contents(first.contents)
  let assert Ok(batch) = fluid_container.decode(decoded, None)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "root"), _),
      0,
      _,
    ),
  ] = batch.messages
  Nil
}

pub fn shared_tree_runtime_socket_preserves_real_group_positions_test() -> Nil {
  let assert Ok(session) = fluid_ids.session_id(peer_session)
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Ok(input) = runtime_fixture.read(fixture.input, session)
  let assert [group] = input.operations
  let assert Ok(contents) = socket.container_contents(group.contents)
  let assert Some(raw_metadata) = group.metadata
  let assert Ok(metadata) = decode.run(raw_metadata, wire.json_value_decoder())
  let assert Ok(decoded) = fluid_container.decode(contents, Some(metadata))
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      1,
      _,
    ),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      2,
      _,
    ),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      3,
      _,
    ),
  ] = decoded.messages
  decoded.grouped |> expect.to_be_true()
  group.client_sequence_number |> expect.to_equal(1)
  group.sequence_number |> expect.to_equal(3)
}

pub fn shared_tree_runtime_bootstrap_corpus_test() {
  fixtures.assert_case("bootstrap-map-handles", runtime_fixture.run_bootstrap)
}

pub fn shared_tree_runtime_batched_corpus_test() {
  fixtures.assert_case("batched-commits", runtime_fixture.run_batched)
}

pub fn shared_tree_runtime_expected_values_do_not_drive_replay_test() {
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let changed_expected =
    json.object([
      #("observations", json.array([json.string("wrong")], fn(x) { x })),
    ])
  let assert Ok(actual) = runtime_fixture.run_batched(fixture.input)
  fixtures.first_difference(actual, fixture.expected)
  |> expect.to_equal(Ok(Nil))
  fixtures.first_difference(actual, changed_expected)
  |> expect.to_be_error()
  Nil
}

pub fn shared_tree_runtime_bridge_decodes_captured_group_with_allocation_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Some(compressor) = core.compressor
  let assert Ok(input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [group] = input.operations
  let assert Ok(contents) = socket.container_contents(group.contents)
  let assert Some(raw_metadata) = group.metadata
  let assert Ok(metadata) = decode.run(raw_metadata, wire.json_value_decoder())
  let assert Ok(decoded) = fluid_container.decode(contents, Some(metadata))
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(range), 0, _),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), first),
      1,
      _,
    ),
    ..
  ] = decoded.messages
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(channel.TreeState(state)) = dict.get(core.channels, "A/_C")
  let assert Ok(#(commit, message)) =
    tree_runtime.decode_message(json.to_string(first), state, compressor)
  commit.revision |> expect.to_equal(message.commit.revision)
  commit.originator |> expect.to_equal(message.commit.originator)
  let assert Ok(_) = tree_runtime.identity_order(state, commit, compressor)
  let #(received, _, _) =
    tree_runtime.receive_commit(
      state,
      commit,
      tree_types.SequencePoint(group.sequence_number, 0),
      group.reference_sequence_number,
      group.minimum_sequence_number,
      compressor,
    )
    |> expect.to_be_ok
  tree_kernel.history_view(received).sequenced.trunk
  |> list.length
  |> expect.to_equal(1)
  Nil
}

pub fn shared_tree_runtime_allocates_before_content_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(next, events, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("native")),
    ])
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      1,
      _,
    ),
  ] = batch.messages
  let assert Some(outer) = outbound.metadata
  json.parse(json.to_string(outer), decode.at(["groupedOpCount"], decode.int))
  |> expect.to_equal(Ok(2))
  let assert [
    fluid_container.ContainerMessage(_, _, Some(first)),
    fluid_container.ContainerMessage(_, _, Some(last)),
  ] = batch.messages
  json.parse(json.to_string(first), decode.at(["batch"], decode.bool))
  |> expect.to_equal(Ok(True))
  json.parse(json.to_string(last), decode.at(["batch"], decode.bool))
  |> expect.to_equal(Ok(False))
  next.next_client_sequence_number
  |> expect.to_equal(core.next_client_sequence_number + 1)
  list.length(next.in_flight) |> expect.to_equal(1)
  list.length(events) |> expect.to_equal(2)
  let assert Some(compressor) = next.compressor
  let #(_, unfinalized) = fluid_ids.take_unfinalized_range(compressor)
  let assert Some(fluid_ids.CreationRange(_, Some(_))) = unfinalized
  runtime_core.tree_read(next, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("native"))))
}

pub fn shared_tree_runtime_receives_captured_group_with_tree_ordinals_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Some(compressor) = core.compressor
  let assert Ok(input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [group] = input.operations
  let #(next, ingested) =
    runtime_core.handle_sequenced(core, group) |> expect.to_be_ok
  let assert Ok(channel.TreeState(tree)) = dict.get(next.channels, "A/_C")
  let history = tree_kernel.history_view(tree)
  list.map(history.sequenced.trunk, fn(entry) { entry.point })
  |> expect.to_equal([
    tree_types.SequencePoint(3, 0),
    tree_types.SequencePoint(3, 1),
    tree_types.SequencePoint(3, 2),
  ])
  next.last_seen_sequence_number |> expect.to_equal(3)
  next.minimum_sequence_number |> expect.to_equal(group.minimum_sequence_number)
  list.length(ingested.events) |> expect.to_equal(4)
}

pub fn shared_tree_runtime_tree_ordinals_ignore_other_routes_test() {
  let assert Ok(#(input, prefix)) = runtime_fixture.routed_seed_input()
  let assert [_, runtime_core.ChannelSeed(_, attributes, snapshot)] =
    input.channels
  let assert [view] = input.tree_views
  let route = fluid_container.Route("A", "_D")
  let assert Ok(second_id) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(seed) =
    runtime_core.bootstrap_seed(
      runtime_core.BootstrapSeedInput(
        ..input,
        channels: list.append(input.channels, [
          runtime_core.ChannelSeed(route, attributes, snapshot),
        ]),
        tree_views: list.append(input.tree_views, [
          runtime_core.TreeViewSeed(route, second_id, view.view),
        ]),
      ),
    )
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("reader", prefix, 2),
      seed,
    )
  let assert Some(compressor) = core.compressor
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Ok(fixture_input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [group] = fixture_input.operations
  let assert Ok(contents) = socket.container_contents(group.contents)
  let assert Some(raw_metadata) = group.metadata
  let assert Ok(metadata) = decode.run(raw_metadata, wire.json_value_decoder())
  let assert Ok(batch) = fluid_container.decode(contents, Some(metadata))
  let assert [
    fluid_container.ContainerMessage(allocation, _, _),
    fluid_container.ContainerMessage(first, _, _),
    fluid_container.ContainerMessage(second, _, _),
    fluid_container.ContainerMessage(third, _, _),
  ] = batch.messages
  let assert fluid_container.ChannelOperation(_, first_contents) = first
  let also_first = fluid_container.ChannelOperation(route, first_contents)
  let map =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "root"),
      wire_op.encode_map_operation(map_kernel.Set("label", json.string("map"))),
    )
  let encoded =
    batch_message([allocation, first, map, also_first, second, third])
  let message =
    types.SequencedDocumentMessage(
      ..encoded,
      sequence_number: 3,
      reference_sequence_number: group.reference_sequence_number,
    )
  let #(next, _) =
    runtime_core.handle_sequenced(core, message) |> expect.to_be_ok
  let assert Ok(channel.TreeState(one)) = dict.get(next.channels, "A/_C")
  let assert Ok(channel.TreeState(two)) = dict.get(next.channels, "A/_D")
  list.map(tree_kernel.history_view(one).sequenced.trunk, fn(item) {
    item.point
  })
  |> expect.to_equal([
    tree_types.SequencePoint(3, 0),
    tree_types.SequencePoint(3, 1),
    tree_types.SequencePoint(3, 2),
  ])
  list.map(tree_kernel.history_view(two).sequenced.trunk, fn(item) {
    item.point
  })
  |> expect.to_equal([tree_types.SequencePoint(3, 0)])
}

pub fn shared_tree_runtime_refuses_invalid_local_batch_atomically_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Some(compressor) = core.compressor
  let assert Ok(before) = fluid_ids.serialize(compressor, True)
  runtime_core.submit_tree_edits(core, "A/_C", [
    tree_types.SetField(["title"], tree_types.StringValue("valid")),
    tree_types.ClearField(["title"]),
  ])
  |> expect.to_be_error()
  let assert Some(compressor) = core.compressor
  fluid_ids.serialize(compressor, True) |> expect.to_equal(Ok(before))
  core.in_flight |> expect.to_equal([])
  core.next_client_sequence_number |> expect.to_equal(1)
  runtime_core.tree_read(core, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue(""))))
}

pub fn shared_tree_runtime_invalid_edits_do_not_allocate_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Some(compressor) = core.compressor
  let assert Ok(before) = fluid_ids.serialize(compressor, True)
  let assert Ok(channel.TreeState(tree)) = dict.get(core.channels, "A/_C")
  let assert Ok(snapshot) = tree_kernel.snapshot(tree)
  let invalid = [
    tree_types.SetField(["title"], tree_types.BooleanValue(True)),
    tree_types.SetField(
      ["title"],
      tree_types.ObjectValue("not-in-stored-schema", []),
    ),
    tree_types.ClearField(["title"]),
    tree_types.SetField(["unknown"], tree_types.StringValue("bad")),
  ]
  list.each(invalid, fn(edit) {
    runtime_core.submit_tree_edits(core, "A/_C", [edit])
    |> expect.to_be_error()
    let assert Some(current) = core.compressor
    fluid_ids.serialize(current, True) |> expect.to_equal(Ok(before))
    let assert Ok(channel.TreeState(current_tree)) =
      dict.get(core.channels, "A/_C")
    tree_kernel.snapshot(current_tree) |> expect.to_equal(Ok(snapshot))
    core.in_flight |> expect.to_equal([])
    core.next_client_sequence_number |> expect.to_equal(1)
  })
}

pub fn shared_tree_runtime_reads_report_channel_and_path_errors_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  runtime_core.tree_read(core, "A/missing", [])
  |> expect.to_equal(Error(runtime_core.UnknownChannel("A/missing", 2)))
  runtime_core.tree_read(core, "A/root", [])
  |> expect.to_equal(
    Error(runtime_core.WrongChannelType(
      "A/root",
      channel.TreeChannel,
      channel.MapChannel,
    )),
  )
  runtime_core.tree_read(core, "A/_C", ["missing", "nested"])
  |> expect.to_equal(
    Error(runtime_core.TreeOperationFailed(
      "A/_C",
      tree_types.InvalidEdit(
        ["missing", "nested"],
        "field is not an optional field",
      ),
    )),
  )
}

pub fn shared_tree_runtime_acknowledges_local_group_once_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("new")),
      tree_types.SetField(["title"], tree_types.StringValue("final")),
    ])
  let assert Ok(contents) =
    json.parse(json.to_string(outbound.contents), decode.dynamic)
  let assert Some(raw_metadata) = outbound.metadata
  let assert Ok(metadata) =
    json.parse(json.to_string(raw_metadata), decode.dynamic)
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([]),
      client_id: Some(pending.client_id),
      sequence_number: 3,
      client_sequence_number: outbound.client_sequence_number,
      reference_sequence_number: outbound.reference_sequence_number,
      contents: contents,
      metadata: Some(metadata),
    )
  let #(settled, ingested) =
    runtime_core.handle_sequenced(pending, message) |> expect.to_be_ok
  settled.in_flight |> expect.to_equal([])
  let assert [
    #("A/_C", channel.TreeCommitSettled(_, tree_types.FullyApplied)),
    #("A/_C", channel.TreeCommitSettled(_, tree_types.FullyApplied)),
  ] = ingested.events
  let assert Ok(channel.TreeState(tree)) = dict.get(settled.channels, "A/_C")
  list.length(tree_kernel.history_view(tree).sequenced.trunk)
  |> expect.to_equal(2)
}

pub fn shared_tree_runtime_foreign_author_cannot_ack_local_tree_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("local")),
    ])
  let foreign = from_outbound(outbound)
  case runtime_core.handle_sequenced(pending, foreign) {
    Error(runtime_core.AckMismatch(
      "local tree commit requires its own transport submission",
    )) -> Nil
    Error(error) -> panic as { string.inspect(error) }
    Ok(#(_, ingested)) -> panic as { string.inspect(ingested.events) }
  }
  let genuine =
    types.SequencedDocumentMessage(
      ..foreign,
      client_id: Some(pending.client_id),
    )
  let #(settled, ingested) =
    runtime_core.handle_sequenced(pending, genuine) |> expect.to_be_ok()
  settled.in_flight |> expect.to_equal([])
  ingested.events |> list.length |> expect.to_equal(1)
  let event = list.first(ingested.events) |> expect.to_be_ok
  event.0 |> expect.to_equal("A/_C")
  case event.1 {
    channel.TreeCommitSettled(_, outcome) ->
      outcome |> expect.to_equal(tree_types.FullyApplied)
    _ -> panic as "expected tree commit settlement"
  }
}

pub fn shared_tree_runtime_group_without_explicit_id_test() {
  let core = core_from(seed_input())
  let operation =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "root"),
      wire_op.encode_map_operation(map_kernel.Set("status", json.string("live"))),
    )
  let assert Ok(encoded) =
    fluid_container.encode_batch(
      fluid_container.DecodedBatch(True, None, [
        fluid_container.ContainerMessage(
          operation,
          0,
          Some(json.object([#("batch", json.bool(True))])),
        ),
        fluid_container.ContainerMessage(
          operation,
          1,
          Some(json.object([#("batch", json.bool(False))])),
        ),
      ]),
    )
  let assert Ok(contents) = json.parse(json.to_string(encoded), decode.dynamic)
  let assert Ok(metadata) = json.parse("{\"groupedOpCount\":2}", decode.dynamic)
  let #(next, _) =
    runtime_core.handle_sequenced(
      core,
      types.SequencedDocumentMessage(
        ..batch_message([]),
        contents: contents,
        metadata: Some(metadata),
      ),
    )
    |> expect.to_be_ok()
  next.last_seen_sequence_number |> expect.to_equal(1)
}

pub fn shared_tree_runtime_allocation_only_advances_document_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(session) =
    fluid_ids.session_id("50000000-0000-4000-8000-000000000005")
  let assert Ok(#(compressor, _)) = fluid_ids.generate(fluid_ids.new(session))
  let assert #(_, Some(range)) = fluid_ids.take_creation_range(compressor)
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([fluid_container.IdAllocation(range)]),
      sequence_number: 3,
    )
  let #(next, ingested) =
    runtime_core.handle_sequenced(core, message) |> expect.to_be_ok
  next.last_seen_sequence_number |> expect.to_equal(3)
  ingested.events |> expect.to_equal([])
  let assert Some(compressor) = next.compressor
  let assert Ok(_) = fluid_ids.serialize(compressor, False)
  let assert Ok(channel.TreeState(tree)) = dict.get(next.channels, "A/_C")
  tree_kernel.history_view(tree).sequenced.sequence_number |> expect.to_equal(3)
}

pub fn shared_tree_runtime_rejects_bad_later_child_without_allocation_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Some(compressor) = core.compressor
  let assert Ok(before) = fluid_ids.serialize(compressor, True)
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("candidate")),
    ])
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [fluid_container.ContainerMessage(allocation, _, _), ..] =
    batch.messages
  let bad =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "_C"),
      json.object([#("version", json.int(999))]),
    )
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([allocation, bad]),
      sequence_number: 3,
    )
  runtime_core.handle_sequenced(core, message) |> expect.to_be_error()
  fluid_ids.serialize(compressor, True) |> expect.to_equal(Ok(before))
  core.last_seen_sequence_number |> expect.to_equal(2)
  core.in_flight |> expect.to_equal([])
}

pub fn shared_tree_runtime_bad_final_child_rolls_back_tree_and_map_test() {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("rejected")),
    ])
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(allocation, _, _),
    fluid_container.ContainerMessage(commit, _, _),
  ] = batch.messages
  let map =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "root"),
      wire_op.encode_map_operation(map_kernel.Set("marker", json.int(1))),
    )
  let invalid =
    fluid_container.ChannelOperation(
      fluid_container.Route("missing", "root"),
      wire_op.encode_map_operation(map_kernel.Clear),
    )
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([allocation, commit, map, invalid]),
      sequence_number: 3,
      reference_sequence_number: 2,
    )
  runtime_core.handle_sequenced(reader, message)
  |> expect.to_equal(Error(runtime_core.UnknownChannel("missing/root", 3)))
  runtime_core.tree_read(reader, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue(""))))
  runtime_core.get(reader, "A/root", "marker") |> expect.to_equal(Error(Nil))
  reader.last_seen_sequence_number |> expect.to_equal(2)
  let assert Some(compressor) = reader.compressor
  let #(_, unsubmitted) = fluid_ids.take_unfinalized_range(compressor)
  unsubmitted |> expect.to_equal(None)
}

pub fn shared_tree_runtime_rejects_forged_own_child_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(#(pending, _, [outbound])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("one")),
    ])
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [fluid_container.ContainerMessage(allocation, _, _), _] =
    batch.messages
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([allocation]),
      client_id: Some(pending.client_id),
      sequence_number: 3,
      client_sequence_number: outbound.client_sequence_number,
      reference_sequence_number: outbound.reference_sequence_number,
    )
  runtime_core.handle_sequenced(pending, message)
  |> expect.to_equal(
    Error(runtime_core.AckMismatch(
      "outer submission does not match pending items",
    )),
  )
  list.length(pending.in_flight) |> expect.to_equal(1)
}

pub fn shared_tree_runtime_refuses_tree_commit_without_allocation_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Some(compressor) = core.compressor
  let assert Ok(input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [group] = input.operations
  let assert Ok(contents) = socket.container_contents(group.contents)
  let assert Some(raw_metadata) = group.metadata
  let assert Ok(metadata) = decode.run(raw_metadata, wire.json_value_decoder())
  let assert Ok(batch) = fluid_container.decode(contents, Some(metadata))
  let assert [_, fluid_container.ContainerMessage(commit, _, _), ..] =
    batch.messages
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([commit]),
      sequence_number: 3,
      reference_sequence_number: group.reference_sequence_number,
    )
  runtime_core.handle_sequenced(core, message) |> expect.to_be_error()
  core.last_seen_sequence_number |> expect.to_equal(2)
}

fn remote_writer_core() -> runtime_core.Core {
  let assert Ok(#(input, prefix)) = runtime_fixture.routed_seed_input()
  let assert Some(compressor) = input.compressor
  let assert Ok(serialized) = fluid_ids.serialize(compressor, False)
  let assert Ok(session) =
    fluid_ids.session_id("50000000-0000-4000-8000-000000000005")
  let assert Ok(remote_compressor) = fluid_ids.deserialize(serialized, session)
  let assert Ok(seed) =
    runtime_core.bootstrap_seed(
      runtime_core.BootstrapSeedInput(
        ..input,
        compressor: Some(remote_compressor),
      ),
    )
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_seeded(
      runtime_fixture.connected("remote-writer", prefix, 2),
      seed,
    )
  core
}

fn from_outbound(
  outbound: wire.OutboundOperation,
) -> types.SequencedDocumentMessage(dynamic.Dynamic) {
  let assert Ok(contents) =
    json.parse(json.to_string(outbound.contents), decode.dynamic)
  let metadata = case outbound.metadata {
    None -> None
    Some(value) -> {
      let assert Ok(decoded) = json.parse(json.to_string(value), decode.dynamic)
      Some(decoded)
    }
  }
  types.SequencedDocumentMessage(
    ..batch_message([]),
    client_id: Some("remote-writer"),
    sequence_number: 3,
    client_sequence_number: outbound.client_sequence_number,
    reference_sequence_number: outbound.reference_sequence_number,
    contents: contents,
    metadata: metadata,
  )
}

pub fn shared_tree_runtime_remote_group_emits_one_tree_event_test() {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let assert Ok(#(_, local_events, [outbound])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("first")),
      tree_types.SetField(["title"], tree_types.StringValue("second")),
      tree_types.SetField(["title"], tree_types.StringValue("third")),
    ])
  list.length(local_events) |> expect.to_equal(4)
  let #(reader, ingested) =
    runtime_core.handle_sequenced(reader, from_outbound(outbound))
    |> expect.to_be_ok
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(False))),
  ] = ingested.events
  runtime_core.tree_read(reader, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("third"))))
  let assert Ok(channel.TreeState(tree)) = dict.get(reader.channels, "A/_C")
  list.length(tree_kernel.history_view(tree).sequenced.trunk)
  |> expect.to_equal(3)
}

pub fn shared_tree_runtime_net_zero_group_retains_history_without_events_test() {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let assert Ok(#(_, local_events, [outbound])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("temporary")),
      tree_types.SetField(["title"], tree_types.StringValue("")),
    ])
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, True, True),
    ),
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, True, True),
    ),
  ] = local_events
  let #(reader, ingested) =
    runtime_core.handle_sequenced(reader, from_outbound(outbound))
    |> expect.to_be_ok
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
  ] = ingested.events
  let assert Ok(channel.TreeState(tree)) = dict.get(reader.channels, "A/_C")
  list.length(tree_kernel.history_view(tree).sequenced.trunk)
  |> expect.to_equal(2)
}

pub fn shared_tree_runtime_next_range_includes_rollback_revisions_test() {
  let writer = remote_writer_core()
  let assert Ok(#(pending, _, [_])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("pending")),
    ])
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Some(compressor) = pending.compressor
  let assert Ok(input) =
    runtime_fixture.read(fixture.input, fluid_ids.local_session(compressor))
  let assert [group] = input.operations
  let #(rebased, _) =
    runtime_core.handle_sequenced(pending, group) |> expect.to_be_ok
  let assert Some(compressor) = rebased.compressor
  let #(_, unsubmitted) = fluid_ids.take_creation_range(compressor)
  let assert Some(fluid_ids.CreationRange(_, Some(rollbacks))) = unsubmitted
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(rebased, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("next")),
    ])
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.IdAllocation(fluid_ids.CreationRange(_, Some(ids))),
      0,
      _,
    ),
    ..
  ] = batch.messages
  ids.first_gen_count |> expect.to_equal(rollbacks.first_gen_count)
  { ids.count > rollbacks.count } |> expect.to_be_true()
}

pub fn shared_tree_runtime_gap_drains_tree_batch_once_test() {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let writer = remote_writer_core()
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.SetField(["title"], tree_types.StringValue("after-gap")),
    ])
  let future =
    types.SequencedDocumentMessage(
      ..from_outbound(outbound),
      sequence_number: 4,
    )
  let #(buffered, ingested) =
    runtime_core.handle_sequenced(reader, future) |> expect.to_be_ok
  ingested.request_operations_from |> expect.to_equal(Some(2))
  ingested.events |> expect.to_equal([])
  let earlier =
    types.SequencedDocumentMessage(..batch_message([]), sequence_number: 3)
  let #(drained, ingested) =
    runtime_core.handle_sequenced(buffered, earlier) |> expect.to_be_ok
  drained.last_seen_sequence_number |> expect.to_equal(4)
  let assert [
    #(
      "A/_C",
      channel.TreeCommitApplied(_, tree_types.DefaultCommit, False, False),
    ),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(False))),
  ] = ingested.events
  let #(duplicate, ignored) =
    runtime_core.handle_sequenced(drained, future) |> expect.to_be_ok
  duplicate.last_seen_sequence_number |> expect.to_equal(4)
  ignored.events |> expect.to_equal([])
}

pub fn hot_path_core(tree_count: Int, entry_count: Int) -> runtime_core.Core {
  let entries =
    list.repeat(Nil, entry_count)
    |> list.index_map(fn(_, index) {
      #(int.to_string(index), tree_types.StringValue("entry"))
    })
  let core =
    map_core_for_root(
      "reader",
      peer_session,
      tree_types.ObjectValue("org.watershed.shared-tree.m2.Root", [
        #(
          "items",
          tree_types.MapValue(
            "org.watershed.shared-tree.m2.DynamicMap",
            entries,
          ),
        ),
      ]),
    )
  let assert Ok(state) = dict.get(core.channels, "A/_C")
  list.repeat(Nil, tree_count - 1)
  |> list.index_map(fn(_, index) { index + 2 })
  |> list.fold(core, fn(core, index) {
    let address = "A/tree-" <> int.to_string(index)
    runtime_core.Core(
      ..core,
      channels: dict.insert(core.channels, address, state),
      channel_order: list.append(core.channel_order, [address]),
    )
  })
}

pub fn hot_path_map_delivery(core: runtime_core.Core) -> runtime_core.Core {
  let map =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "root"),
      wire_op.encode_map_operation(map_kernel.Set("status", json.string("live"))),
    )
  let message =
    types.SequencedDocumentMessage(
      ..batch_message([map]),
      sequence_number: core.last_seen_sequence_number + 1,
    )
  let #(next, ingested) =
    runtime_core.handle_sequenced(core, message) |> expect.to_be_ok
  let tree_events =
    list.filter(ingested.events, fn(event) {
      case event.1 {
        channel.TreeEvent(_) -> True
        _ -> False
      }
    })
  tree_events |> expect.to_equal([])
  runtime_core.get(next, "A/root", "status")
  |> expect.to_equal(Ok(json.string("live")))
  next
}

pub fn hot_path_control_read(core: runtime_core.Core) -> Nil {
  let assert Ok(Some(_)) = runtime_core.tree_read(core, "A/_C", [])
  Nil
}

pub fn shared_tree_runtime_hot_path_non_tree_delivery_test() {
  [1, 8]
  |> list.each(fn(tree_count) {
    [1, 256]
    |> list.each(fn(entry_count) {
      let before = hot_path_core(tree_count, entry_count)
      let after = hot_path_map_delivery(before)
      after.last_seen_sequence_number
      |> expect.to_equal(before.last_seen_sequence_number + 1)
      list.each(after.channel_order, fn(address) {
        case
          dict.get(before.channels, address),
          dict.get(after.channels, address)
        {
          Ok(channel.TreeState(previous)), Ok(channel.TreeState(current)) -> {
            tree_kernel.read(current, [])
            |> expect.to_equal(tree_kernel.read(previous, []))
            tree_kernel.history_view(current).sequenced.trunk
            |> expect.to_equal(
              tree_kernel.history_view(previous).sequenced.trunk,
            )
          }
          _, _ -> Nil
        }
      })
    })
  })
}

pub fn shared_tree_runtime_hot_path_remote_delivery_only_changes_target_test() {
  let reader = hot_path_core(8, 256)
  let writer =
    map_core_for_root(
      "writer",
      "50000000-0000-4000-8000-000000000005",
      tree_types.ObjectValue("org.watershed.shared-tree.m2.Root", [
        #(
          "items",
          tree_types.MapValue("org.watershed.shared-tree.m2.DynamicMap", []),
        ),
      ]),
    )
  let assert Ok(#(_, _, [outbound])) =
    runtime_core.submit_tree_edits(writer, "A/_C", [
      tree_types.MapSet(["items"], "new", tree_types.StringValue("value")),
    ])
  let #(updated, ingested) =
    runtime_core.handle_sequenced(
      reader,
      map_message(writer, outbound, reader.last_seen_sequence_number + 1),
    )
    |> expect.to_be_ok
  let assert [
    #("A/_C", channel.TreeCommitApplied(_, _, False, False)),
    #("A/_C", channel.TreeEvent(tree_kernel.TreeChanged(False))),
  ] = ingested.events
  runtime_core.tree_map_get(updated, "A/_C", ["items"], "new")
  |> expect.to_equal(Ok(Some(tree_types.StringValue("value"))))
  let assert Ok(channel.TreeState(untouched)) =
    dict.get(updated.channels, "A/tree-8")
  tree_kernel.history_view(untouched).sequenced.trunk |> expect.to_equal([])
  let assert Ok(channel.TreeState(original)) =
    dict.get(reader.channels, "A/tree-8")
  tree_kernel.read(untouched, [])
  |> expect.to_equal(tree_kernel.read(original, []))
}

pub fn shared_tree_runtime_non_tree_messages_keep_tree_history_test() {
  let assert Ok(reader) = runtime_fixture.routed_core()
  let assert Ok(#(_, prefix)) = runtime_fixture.routed_seed_input()
  let assert [joined, ..] = prefix
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(#(compressor, _)) = fluid_ids.generate(fluid_ids.new(session))
  let assert #(_, Some(range)) = fluid_ids.take_creation_range(compressor)
  let map =
    fluid_container.ChannelOperation(
      fluid_container.Route("A", "root"),
      wire_op.encode_map_operation(map_kernel.Set("status", json.string("live"))),
    )
  let messages = [
    types.SequencedDocumentMessage(
      ..joined,
      sequence_number: 3,
      minimum_sequence_number: 1,
    ),
    types.SequencedDocumentMessage(
      ..batch_message([map]),
      sequence_number: 4,
      minimum_sequence_number: 1,
    ),
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 5,
      minimum_sequence_number: 2,
      message_type: "noop",
    ),
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 6,
      minimum_sequence_number: 2,
    ),
    types.SequencedDocumentMessage(
      ..batch_message([fluid_container.IdAllocation(range)]),
      sequence_number: 7,
      minimum_sequence_number: 3,
    ),
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 8,
      minimum_sequence_number: 3,
      message_type: "leave",
      data: Some("\"departing\""),
    ),
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 9,
      minimum_sequence_number: 9,
      message_type: "noClient",
      client_id: None,
    ),
  ]
  let #(reader, _) =
    list.fold(messages, #(reader, 2), fn(acc, message) {
      let #(core, previous) = acc
      let #(core, _) =
        runtime_core.handle_sequenced(core, message) |> expect.to_be_ok
      let assert Ok(channel.TreeState(tree)) = dict.get(core.channels, "A/_C")
      tree_kernel.history_view(tree).sequenced.sequence_number
      |> expect.to_equal(previous + 1)
      tree_kernel.history_view(tree).sequenced.minimum_sequence_number
      |> expect.to_equal(0)
      #(core, previous + 1)
    })
  reader.last_seen_sequence_number |> expect.to_equal(9)
}

pub fn shared_tree_runtime_empty_group_keeps_tree_watermark_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let assert Ok(metadata) =
    json.parse(
      "{\"batchId\":\"empty-batch\",\"groupedOpCount\":0}",
      decode.dynamic,
    )
  let empty =
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 3,
      metadata: Some(metadata),
    )
  let #(core, ingested) =
    runtime_core.handle_sequenced(core, empty) |> expect.to_be_ok
  core.last_seen_sequence_number |> expect.to_equal(3)
  ingested.events |> expect.to_equal([])
  let assert Ok(channel.TreeState(tree)) = dict.get(core.channels, "A/_C")
  tree_kernel.history_view(tree).sequenced.sequence_number |> expect.to_equal(3)
}

pub fn shared_tree_runtime_rejects_regressing_document_minimum_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  let first =
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 3,
      minimum_sequence_number: 2,
    )
  let #(core, _) = runtime_core.handle_sequenced(core, first) |> expect.to_be_ok
  let invalid =
    types.SequencedDocumentMessage(
      ..batch_message([]),
      sequence_number: 4,
      minimum_sequence_number: 1,
    )
  runtime_core.handle_sequenced(core, invalid)
  |> expect.to_equal(
    Error(runtime_core.HistoryGap("minimum sequence number regresses")),
  )
  core.last_seen_sequence_number |> expect.to_equal(3)
}

pub fn shared_tree_runtime_refuses_malformed_membership_message_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  list.each(["join", "leave"], fn(message_type) {
    let malformed =
      types.SequencedDocumentMessage(
        ..batch_message([]),
        sequence_number: 3,
        message_type: message_type,
        data: Some("{}"),
      )
    runtime_core.handle_sequenced(core, malformed)
    |> expect.to_equal(Error(runtime_core.BadOperationContents(3)))
  })
}

pub fn shared_tree_runtime_rejects_empty_edit_batch_test() {
  let assert Ok(core) = runtime_fixture.routed_core()
  runtime_core.submit_tree_edits(core, "A/_C", [])
  |> expect.to_equal(Error(runtime_core.EmptyTreeEditBatch))
}

pub fn shared_tree_runtime_local_checkout_isolates_edits_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let selector = tree_types.LocalCheckout(id)
  let #(core, events, outbound) =
    runtime_core.submit_tree_edits_on(core, address, selector, [
      tree_types.MapSet(
        ["items"],
        "branch",
        tree_types.StringValue("branch-only"),
      ),
    ])
    |> expect.to_be_ok
  outbound |> expect.to_equal([])
  let assert [#("A/_C", tree_types.LocalCheckout(_), _), ..] = events
  {
    runtime_core.tree_read(core, address, ["items", "branch"])
    != Ok(Some(tree_types.StringValue("branch-only")))
  }
  |> expect.to_be_true
  runtime_core.tree_read_on(core, address, selector, ["items", "branch"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("branch-only"))))
}

pub fn shared_tree_runtime_document_merge_publishes_each_commit_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let source = tree_types.LocalCheckout(id)
  let #(core, _, first_outbound) =
    runtime_core.submit_tree_edits_on(core, address, source, [
      tree_types.MapSet(["items"], "first", tree_types.StringValue("one")),
      tree_types.MapSet(["items"], "second", tree_types.StringValue("two")),
    ])
    |> expect.to_be_ok
  first_outbound |> expect.to_equal([])
  let #(core, events, merge_outbound) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      source,
      False,
    )
    |> expect.to_be_ok
  let assert [outbound] = merge_outbound
  let applied =
    list.filter(events, fn(event) {
      case event {
        #(
          "A/_C",
          tree_types.DocumentCheckout,
          channel.TreeCommitApplied(_, tree_types.DefaultCommit, True, True),
        ) -> True
        _ -> False
      }
    })
  applied |> list.length |> expect.to_equal(2)
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      1,
      _,
    ),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "_C"), _),
      2,
      _,
    ),
  ] = batch.messages
  runtime_core.tree_read(core, address, ["items", "second"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("two"))))
  let #(settled, ingested) =
    runtime_core.handle_sequenced(core, map_message(core, outbound, 1))
    |> expect.to_be_ok
  let scoped = runtime_core.scope_tree_events(settled, ingested.events)
  scoped |> list.length |> expect.to_equal(4)
  let selectors = list.map(scoped, fn(event) { event.1 })
  selectors
  |> list.filter(fn(selector) { selector == tree_types.DocumentCheckout })
  |> list.length
  |> expect.to_equal(2)
  selectors
  |> list.filter(fn(selector) { selector == source })
  |> list.length
  |> expect.to_equal(2)
}

pub fn shared_tree_runtime_local_target_merge_has_no_outbound_test() {
  let #(core, address, view) = transaction_core()
  let #(core, source_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let #(core, target_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let source = tree_types.LocalCheckout(source_id)
  let target = tree_types.LocalCheckout(target_id)
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, source, [
      tree_types.MapSet(["items"], "local", tree_types.StringValue("merged")),
    ])
    |> expect.to_be_ok
  let #(core, _, outbound) =
    runtime_core.merge_tree(core, address, target, source, False)
    |> expect.to_be_ok
  outbound |> expect.to_equal([])
  runtime_core.tree_read_on(core, address, target, ["items", "local"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("merged"))))
  runtime_core.tree_read(core, address, ["items", "local"])
  |> expect.to_equal(Ok(None))
}

pub fn shared_tree_runtime_local_transaction_preserves_independent_main_edit_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(id)
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, branch, [
      tree_types.MapSet(["items"], "owner", tree_types.StringValue("discarded")),
    ])
    |> expect.to_be_ok
  let #(core, _, main_outbound) =
    runtime_core.submit_tree_edits_on(
      core,
      address,
      tree_types.DocumentCheckout,
      [
        tree_types.MapSet(
          ["items"],
          "main",
          tree_types.StringValue("preserved"),
        ),
      ],
    )
    |> expect.to_be_ok
  main_outbound |> list.length |> expect.to_equal(1)
  let assert #(core, []) =
    runtime_core.abort_tree_transaction_on(core, address, branch)
    |> expect.to_be_ok
  runtime_core.tree_read(core, address, ["items", "main"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("preserved"))))
  runtime_core.tree_read_on(core, address, branch, ["items", "owner"])
  |> expect.to_equal(Ok(None))
  core.in_flight |> list.length |> expect.to_equal(1)
}

pub fn shared_tree_runtime_document_transaction_preserves_independent_branch_edit_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(id)
  let core =
    runtime_core.begin_tree_transaction(core, address, view, [])
    |> expect.to_be_ok
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, branch, [
      tree_types.MapSet(
        ["items"],
        "branch",
        tree_types.StringValue("preserved"),
      ),
    ])
    |> expect.to_be_ok
  let assert #(core, []) =
    runtime_core.abort_tree_transaction(core, address)
    |> expect.to_be_ok
  runtime_core.tree_read_on(core, address, branch, ["items", "branch"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("preserved"))))
  core.in_flight |> expect.to_equal([])
}

pub fn shared_tree_runtime_local_transaction_commit_preserves_main_submission_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(id)
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, branch, [
      tree_types.MapSet(["items"], "owner", tree_types.StringValue("committed")),
    ])
    |> expect.to_be_ok
  let #(core, _, main_outbound) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "main", tree_types.StringValue("preserved")),
    ])
    |> expect.to_be_ok
  let #(core, _, branch_outbound) =
    runtime_core.commit_tree_transaction_on(core, address, branch)
    |> expect.to_be_ok
  main_outbound |> list.length |> expect.to_equal(1)
  branch_outbound |> expect.to_equal([])
  runtime_core.tree_read(core, address, ["items", "main"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("preserved"))))
  runtime_core.tree_read_on(core, address, branch, ["items", "owner"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("committed"))))
}

pub fn shared_tree_runtime_rejects_branch_schema_authoring_atomically_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let before_channels = core.channels
  let before_compressor = core.compressor
  let before_in_flight = core.in_flight
  runtime_core.submit_tree_upgrade_on(
    core,
    address,
    tree_types.LocalCheckout(id),
    view,
  )
  |> expect.to_equal(
    Error(runtime_core.TreeOperationFailed(
      address,
      tree_types.UnsupportedFeature(
        "branch schema",
        "schema authoring on a local checkout",
      ),
    )),
  )
  core.channels |> expect.to_equal(before_channels)
  core.compressor |> expect.to_equal(before_compressor)
  core.in_flight |> expect.to_equal(before_in_flight)
}

pub fn shared_tree_runtime_fork_survives_main_local_ack_and_remote_updates_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(id)
  let assert #(pending, _, [outbound]) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "local", tree_types.StringValue("pending")),
    ])
    |> expect.to_be_ok
  runtime_core.tree_read_on(pending, address, branch, ["items", "local"])
  |> expect.to_equal(Ok(None))
  let #(pending, _) =
    runtime_core.rebase_tree_onto(
      pending,
      address,
      branch,
      tree_types.DocumentCheckout,
    )
    |> expect.to_be_ok
  runtime_core.tree_read_on(pending, address, branch, ["items", "local"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("pending"))))
  let #(settled, _) =
    runtime_core.handle_sequenced(pending, map_message(pending, outbound, 1))
    |> expect.to_be_ok

  let remote = map_core_for("remote", "50000000-0000-4000-8000-000000000005")
  let assert #(remote, _, [remote_outbound]) =
    runtime_core.submit_tree_edits(remote, address, [
      tree_types.MapSet(
        ["items"],
        "remote",
        tree_types.StringValue("sequenced"),
      ),
    ])
    |> expect.to_be_ok
  let #(received, _) =
    runtime_core.handle_sequenced(
      settled,
      map_message(remote, remote_outbound, 2),
    )
    |> expect.to_be_ok
  runtime_core.tree_read_on(received, address, branch, ["items", "remote"])
  |> expect.to_equal(Ok(None))
  let #(rebased, _) =
    runtime_core.rebase_tree_onto(
      received,
      address,
      branch,
      tree_types.DocumentCheckout,
    )
    |> expect.to_be_ok
  runtime_core.tree_read_on(rebased, address, branch, ["items", "remote"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("sequenced"))))
}

pub fn shared_tree_runtime_rejects_document_rebase_before_mutation_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let before_channels = core.channels
  let before_compressor = core.compressor
  let before_in_flight = core.in_flight
  runtime_core.rebase_tree_onto(
    core,
    address,
    tree_types.DocumentCheckout,
    tree_types.LocalCheckout(id),
  )
  |> expect.to_be_error
  core.channels |> expect.to_equal(before_channels)
  core.compressor |> expect.to_equal(before_compressor)
  core.in_flight |> expect.to_equal(before_in_flight)
}

pub fn shared_tree_runtime_branch_disposal_is_idempotent_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let selector = tree_types.LocalCheckout(id)
  let core =
    runtime_core.dispose_tree_branch(core, address, selector)
    |> expect.to_be_ok
  let core =
    runtime_core.dispose_tree_branch(core, address, selector)
    |> expect.to_be_ok
  runtime_core.tree_branch_status(core, address, selector)
  |> expect.to_equal(runtime_core.BranchDisposed)
}

pub fn shared_tree_runtime_branch_revert_stays_local_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let selector = tree_types.LocalCheckout(id)
  let assert #(core, events, []) =
    runtime_core.submit_tree_edits_on(core, address, selector, [
      tree_types.MapSet(["items"], "undo", tree_types.StringValue("local")),
    ])
    |> expect.to_be_ok
  let assert [#(_, _, channel.TreeCommitApplied(revision, _, True, True)), ..] =
    events
  let #(core, id) =
    runtime_core.retain_tree_revertible_on(
      core,
      address,
      selector,
      revision,
      tree_types.DefaultCommit,
    )
    |> expect.to_be_ok
  let #(core, events, outbound) =
    runtime_core.revert_tree_on(core, address, selector, id)
    |> expect.to_be_ok
  outbound |> expect.to_equal([])
  let assert [
    #(_, _, channel.TreeCommitApplied(_, tree_types.UndoCommit, True, True)),
    ..
  ] = events
  runtime_core.tree_read_on(core, address, selector, ["items", "undo"])
  |> expect.to_equal(Ok(None))
  runtime_core.tree_read(core, address, ["items", "undo"])
  |> expect.to_equal(Ok(None))
  runtime_core.tree_revertible_is_valid_on(core, address, selector, id)
  |> expect.to_be_true
}

pub fn shared_tree_runtime_fork_survives_noop_sequence_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let noop = batch_message([])
  let #(core, _) =
    runtime_core.handle_sequenced(core, noop)
    |> expect.to_be_ok
  runtime_core.tree_branch_status(core, address, tree_types.LocalCheckout(id))
  |> expect.to_equal(runtime_core.BranchValid)
}

pub fn shared_tree_runtime_document_revertible_survives_ack_test() {
  let #(core, address, _) = transaction_core()
  let assert #(core, events, [outbound]) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "pin", tree_types.StringValue("value")),
    ])
    |> expect.to_be_ok
  let revision = applied_revision(events)
  let #(core, id) =
    runtime_core.retain_tree_revertible_on(
      core,
      address,
      tree_types.DocumentCheckout,
      revision,
      tree_types.DefaultCommit,
    )
    |> expect.to_be_ok
  let #(core, _) =
    runtime_core.handle_sequenced(core, map_message(core, outbound, 1))
    |> expect.to_be_ok
  runtime_core.tree_revertible_is_valid_on(
    core,
    address,
    tree_types.DocumentCheckout,
    id,
  )
  |> expect.to_be_true
}

pub fn shared_tree_runtime_disposed_document_revertible_stays_disposed_test() {
  let #(core, address, _) = transaction_core()
  let assert #(core, events, [outbound]) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "pin", tree_types.StringValue("value")),
    ])
    |> expect.to_be_ok
  let revision = applied_revision(events)
  let #(core, id) =
    runtime_core.retain_tree_revertible_on(
      core,
      address,
      tree_types.DocumentCheckout,
      revision,
      tree_types.DefaultCommit,
    )
    |> expect.to_be_ok
  let core =
    runtime_core.dispose_tree_revertible_on(
      core,
      address,
      tree_types.DocumentCheckout,
      id,
    )
    |> expect.to_be_ok
  let #(core, _) =
    runtime_core.handle_sequenced(core, map_message(core, outbound, 1))
    |> expect.to_be_ok
  runtime_core.tree_revertible_is_valid_on(
    core,
    address,
    tree_types.DocumentCheckout,
    id,
  )
  |> expect.to_be_false
}

pub fn shared_tree_runtime_transaction_threads_identifier_allocations_test() {
  let #(core, address, view) = identifier_core()
  let #(core, branch_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(branch_id)
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  let assert #(core, [], []) =
    runtime_core.submit_tree_edits_on(core, address, branch, [
      tree_types.ArrayInsert(["left"], 0, [
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("first")),
        ]),
      ]),
      tree_types.ArrayInsert(["left"], 1, [
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("second")),
        ]),
      ]),
    ])
    |> expect.to_be_ok
  let assert Ok(Some(tree_types.StringValue(first))) =
    runtime_core.tree_read_on(core, address, branch, ["left", "0", "id"])
  let assert Ok(Some(tree_types.StringValue(second))) =
    runtime_core.tree_read_on(core, address, branch, ["left", "1", "id"])
  first |> expect.to_not_equal(second)
  let assert #(core, _, []) =
    runtime_core.commit_tree_transaction_on(core, address, branch)
    |> expect.to_be_ok
  runtime_core.tree_read_on(core, address, branch, ["left", "1", "id"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue(second))))
}

pub fn shared_tree_runtime_document_transaction_threads_identifier_allocations_test() {
  let #(core, address, view) = identifier_core()
  let core =
    runtime_core.begin_tree_transaction(core, address, view, [])
    |> expect.to_be_ok
  let assert #(core, [], []) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.ArrayInsert(["left"], 0, [
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("first")),
        ]),
      ]),
      tree_types.ArrayInsert(["left"], 1, [
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("second")),
        ]),
      ]),
    ])
    |> expect.to_be_ok
  let assert Ok(Some(tree_types.StringValue(first))) =
    runtime_core.tree_read(core, address, ["left", "0", "id"])
  let assert Ok(Some(tree_types.StringValue(second))) =
    runtime_core.tree_read(core, address, ["left", "1", "id"])
  first |> expect.to_not_equal(second)
  let assert #(core, _, [_]) =
    runtime_core.commit_tree_transaction(core, address)
    |> expect.to_be_ok
  runtime_core.tree_read(core, address, ["left", "1", "id"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue(second))))
}

pub fn shared_tree_runtime_transaction_resyncs_after_independent_identifier_edit_test() {
  let #(core, address, view) = identifier_core()
  let #(core, branch_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(branch_id)
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  let assert #(core, [], []) =
    runtime_core.submit_tree_edits_on(core, address, branch, [
      tree_types.ArrayInsert(["left"], 0, [
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("first")),
        ]),
      ]),
    ])
    |> expect.to_be_ok
  let assert Ok(Some(tree_types.StringValue(first))) =
    runtime_core.tree_read_on(core, address, branch, ["left", "0", "id"])
  let assert #(core, _, [_]) =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.SetField(
        ["child"],
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("main")),
        ]),
      ),
    ])
    |> expect.to_be_ok
  let assert Ok(Some(tree_types.StringValue(main))) =
    runtime_core.tree_read(core, address, ["child", "id"])
  let assert #(core, [], []) =
    runtime_core.submit_tree_edits_on(core, address, branch, [
      tree_types.ArrayInsert(["left"], 1, [
        tree_types.ObjectValue(identifier_fixture.point_type, [
          #("label", tree_types.StringValue("second")),
        ]),
      ]),
    ])
    |> expect.to_be_ok
  let assert Ok(Some(tree_types.StringValue(second))) =
    runtime_core.tree_read_on(core, address, branch, ["left", "1", "id"])
  first |> expect.to_not_equal(main)
  first |> expect.to_not_equal(second)
  main |> expect.to_not_equal(second)
  let assert #(core, _, []) =
    runtime_core.commit_tree_transaction_on(core, address, branch)
    |> expect.to_be_ok
  let assert #(_, _, [outbound]) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      branch,
      False,
    )
    |> expect.to_be_ok
  let decoded = fluid_container.decode(outbound.contents, outbound.metadata)
  decoded |> expect.to_be_ok
  let messages = case decoded {
    Ok(batch) -> batch.messages
    Error(_) -> []
  }
  messages |> list.length |> expect.to_equal(2)
  let allocation_first = case messages {
    [
      fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
      fluid_container.ContainerMessage(
        fluid_container.ChannelOperation(_, _),
        1,
        _,
      ),
    ] -> True
    _ -> False
  }
  allocation_first |> expect.to_be_true
}

pub fn shared_tree_runtime_transaction_invalid_later_edit_is_atomic_test() {
  let #(core, address, view) = identifier_core()
  let #(core, branch_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(branch_id)
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  let before = core
  runtime_core.submit_tree_edits_on(core, address, branch, [
    tree_types.ArrayInsert(["left"], 0, [
      tree_types.ObjectValue(identifier_fixture.point_type, [
        #("label", tree_types.StringValue("discarded")),
      ]),
    ]),
    tree_types.MapSet(["missing"], "invalid", tree_types.StringValue("bad")),
  ])
  |> expect.to_be_error
  core |> expect.to_equal(before)
  runtime_core.tree_read_on(core, address, branch, ["left", "0"])
  |> expect.to_equal(Ok(None))
}

pub fn shared_tree_runtime_second_merge_publishes_without_allocation_test() {
  let #(core, address, view) = transaction_core()
  let #(core, a_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let a = tree_types.LocalCheckout(a_id)
  let assert #(core, a_events, []) =
    runtime_core.submit_tree_edits_on(core, address, a, [
      tree_types.MapSet(["items"], "r", tree_types.StringValue("R")),
    ])
    |> expect.to_be_ok
  let r = case a_events {
    [#(_, _, channel.TreeCommitApplied(revision, _, _, _)), ..] -> revision
    _ -> panic as "source A produced no commit"
  }
  let #(core, b_id) =
    runtime_core.fork_tree(core, address, a, view)
    |> expect.to_be_ok
  let b = tree_types.LocalCheckout(b_id)
  let assert #(core, b_events, []) =
    runtime_core.submit_tree_edits_on(core, address, b, [
      tree_types.MapSet(["items"], "s", tree_types.StringValue("S")),
    ])
    |> expect.to_be_ok
  let s = case b_events {
    [#(_, _, channel.TreeCommitApplied(revision, _, _, _)), ..] -> revision
    _ -> panic as "source B produced no commit"
  }
  let assert #(core, _, [first]) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      a,
      False,
    )
    |> expect.to_be_ok
  let assert #(core, second_events, [second]) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      b,
      False,
    )
    |> expect.to_be_ok
  let assert Ok(second_batch) =
    fluid_container.decode(second.contents, second.metadata)
  second_batch.messages |> list.length |> expect.to_equal(1)
  let assert Ok(message) = list.first(second_batch.messages)
  case message.kind {
    fluid_container.ChannelOperation(_, _) -> Nil
    other -> panic as { "second merge sent " <> string.inspect(other) }
  }
  let assert [
    #(
      _,
      tree_types.DocumentCheckout,
      channel.TreeCommitApplied(revision, _, _, _),
    ),
    ..
  ] = second_events
  revision |> expect.to_equal(s)
  let #(core, _) =
    runtime_core.handle_sequenced(core, map_message(core, first, 1))
    |> expect.to_be_ok
  let peer = map_core_for("merge-peer", "60000000-0000-4000-8000-000000000006")
  let #(peer, _) =
    runtime_core.handle_sequenced(peer, map_message(core, first, 1))
    |> expect.to_be_ok
  let assert Some(before_reconnect) = core.compressor
  let session = fluid_ids.local_session(before_reconnect)
  let reconnected =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected("merge-rejoined", [], 1),
    )
    |> expect.to_be_ok
    |> runtime_core.go_live
  let assert #(resubmitted, [resent]) =
    runtime_core.resubmit(reconnected)
    |> expect.to_be_ok
  resent.client_sequence_number
  |> expect.to_equal(reconnected.next_client_sequence_number)
  resent.reference_sequence_number |> expect.to_equal(1)
  resent.metadata
  |> expect.to_equal(
    Some(
      json.object([
        #("batchId", json.string("reader_[2]")),
      ]),
    ),
  )
  let assert [
    runtime_core.InFlightBatch(
      grouped: False,
      batch_id: Some("reader_[2]"),
      items: [_],
      ..,
    ),
  ] = resubmitted.in_flight
  let assert Some(after_reconnect) = resubmitted.compressor
  fluid_ids.local_session(after_reconnect) |> expect.to_equal(session)
  let #(core, _) =
    runtime_core.handle_sequenced(
      resubmitted,
      map_message(resubmitted, resent, 2),
    )
    |> expect.to_be_ok
  core.in_flight |> expect.to_equal([])
  let #(peer, _) =
    runtime_core.handle_sequenced(peer, map_message(resubmitted, resent, 2))
    |> expect.to_be_ok
  let assert #(reserved, _, []) =
    runtime_core.submit_tree_edits_on(resubmitted, address, a, [
      tree_types.MapSet(
        ["items"],
        "reserved",
        tree_types.StringValue("local-only"),
      ),
    ])
    |> expect.to_be_ok
  let regrouped =
    runtime_core.adopt_reconnect(
      reserved,
      runtime_fixture.connected("merge-regrouped", [], 1),
    )
    |> expect.to_be_ok
    |> runtime_core.go_live
  let assert #(regrouped, [resent_with_range]) =
    runtime_core.resubmit(regrouped)
    |> expect.to_be_ok
  let assert Some(_) = resent_with_range.metadata
  let regrouped_batch =
    fluid_container.decode(
      resent_with_range.contents,
      resent_with_range.metadata,
    )
    |> expect.to_be_ok
  let assert [
    fluid_container.ContainerMessage(fluid_container.IdAllocation(_), 0, _),
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(_, _),
      1,
      _,
    ),
  ] = regrouped_batch.messages
  let assert [
    runtime_core.InFlightBatch(
      grouped: True,
      batch_id: Some("reader_[2]"),
      items: [_, _],
      ..,
    ),
  ] = regrouped.in_flight
  let #(regrouped, _) =
    runtime_core.handle_sequenced(
      regrouped,
      map_message(regrouped, resent_with_range, 2),
    )
    |> expect.to_be_ok
  regrouped.in_flight |> expect.to_equal([])
  runtime_core.tree_read(core, address, ["items", "r"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("R"))))
  runtime_core.tree_read(core, address, ["items", "s"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("S"))))
  runtime_core.tree_read(peer, address, ["items", "r"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("R"))))
  runtime_core.tree_read(peer, address, ["items", "s"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("S"))))
  r |> expect.to_not_equal(s)
}

pub fn shared_tree_runtime_local_merge_propagates_settlement_scopes_test() {
  let #(core, address, view) = transaction_core()
  let #(core, a_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let a = tree_types.LocalCheckout(a_id)
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, a, [
      tree_types.MapSet(["items"], "r", tree_types.StringValue("R")),
    ])
    |> expect.to_be_ok
  let #(core, b_id) =
    runtime_core.fork_tree(core, address, a, view)
    |> expect.to_be_ok
  let b = tree_types.LocalCheckout(b_id)
  let assert #(core, _, []) =
    runtime_core.merge_tree(core, address, b, a, False)
    |> expect.to_be_ok
  let assert #(core, _, [outbound]) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      b,
      False,
    )
    |> expect.to_be_ok
  let #(core, ingested) =
    runtime_core.handle_sequenced(core, map_message(core, outbound, 1))
    |> expect.to_be_ok
  let selectors =
    runtime_core.scope_tree_events(core, ingested.events)
    |> list.map(fn(event) { event.1 })
  selectors |> list.length |> expect.to_equal(3)
  selectors
  |> list.filter(fn(selector) { selector == a })
  |> list.length
  |> expect.to_equal(1)
  selectors
  |> list.filter(fn(selector) { selector == b })
  |> list.length
  |> expect.to_equal(1)
  selectors
  |> list.filter(fn(selector) { selector == tree_types.DocumentCheckout })
  |> list.length
  |> expect.to_equal(1)
}

pub fn shared_tree_runtime_common_copy_registers_without_extra_operation_test() {
  let #(core, address, view) = transaction_core()
  let #(core, source_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let source = tree_types.LocalCheckout(source_id)
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, source, [
      tree_types.MapSet(["items"], "r", tree_types.StringValue("R")),
    ])
    |> expect.to_be_ok
  let #(core, copy_id) =
    runtime_core.fork_tree(core, address, source, view)
    |> expect.to_be_ok
  let copy = tree_types.LocalCheckout(copy_id)
  let assert #(core, _, [outbound]) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      source,
      False,
    )
    |> expect.to_be_ok
  let assert #(core, _, []) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      copy,
      False,
    )
    |> expect.to_be_ok
  let #(core, ingested) =
    runtime_core.handle_sequenced(core, map_message(core, outbound, 1))
    |> expect.to_be_ok
  let selectors =
    runtime_core.scope_tree_events(core, ingested.events)
    |> list.map(fn(event) { event.1 })
  selectors |> list.contains(copy) |> expect.to_be_true
}

pub fn shared_tree_runtime_disposing_empty_merge_removes_only_source_scope_test() {
  let #(core, address, view) = transaction_core()
  let #(core, source_id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let source = tree_types.LocalCheckout(source_id)
  let assert #(core, _, []) =
    runtime_core.submit_tree_edits_on(core, address, source, [
      tree_types.MapSet(["items"], "r", tree_types.StringValue("R")),
    ])
    |> expect.to_be_ok
  let #(core, peer_id) =
    runtime_core.fork_tree(core, address, source, view)
    |> expect.to_be_ok
  let peer = tree_types.LocalCheckout(peer_id)
  let assert #(core, _, [outbound]) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      source,
      False,
    )
    |> expect.to_be_ok
  let assert #(core, _, []) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      peer,
      False,
    )
    |> expect.to_be_ok
  let assert #(core, _, []) =
    runtime_core.merge_tree(
      core,
      address,
      tree_types.DocumentCheckout,
      source,
      True,
    )
    |> expect.to_be_ok
  let #(core, ingested) =
    runtime_core.handle_sequenced(core, map_message(core, outbound, 1))
    |> expect.to_be_ok
  let selectors =
    runtime_core.scope_tree_events(core, ingested.events)
    |> list.map(fn(event) { event.1 })
  selectors |> list.contains(source) |> expect.to_be_false
  selectors |> list.contains(peer) |> expect.to_be_true
}

pub fn shared_tree_runtime_rejects_disposal_of_transaction_owner_test() {
  let #(core, address, view) = transaction_core()
  let #(core, id) =
    runtime_core.fork_tree(core, address, tree_types.DocumentCheckout, view)
    |> expect.to_be_ok
  let branch = tree_types.LocalCheckout(id)
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  runtime_core.dispose_tree_branch(core, address, branch)
  |> expect.to_be_error
  runtime_core.tree_branch_status(core, address, branch)
  |> expect.to_equal(runtime_core.BranchValid)
  let assert #(core, []) =
    runtime_core.abort_tree_transaction_on(core, address, branch)
    |> expect.to_be_ok
  let core =
    runtime_core.begin_tree_transaction_on(core, address, branch, view, [])
    |> expect.to_be_ok
  let assert #(core, []) =
    runtime_core.abort_tree_transaction_on(core, address, branch)
    |> expect.to_be_ok
  let result =
    runtime_core.submit_tree_edits(core, address, [
      tree_types.MapSet(["items"], "main", tree_types.StringValue("usable")),
    ])
    |> expect.to_be_ok
  result.2 |> list.length |> expect.to_equal(1)
}

pub fn shared_tree_runtime_rejects_ungrouped_compression_test() -> Nil {
  fluid_container.decode(
    json.object([
      #("type", json.string("idAllocation")),
      #("compression", json.string("lz4")),
      #("contents", json.object([])),
    ]),
    None,
  )
  |> expect.to_equal(Error(fluid_container.UnsupportedCompression("lz4")))
}

pub fn shared_tree_runtime_fixture_refuses_missing_prefix_test() -> Nil {
  let assert Ok(session) = fluid_ids.session_id(peer_session)
  let assert Ok(fixture) = fixtures.load("batched-commits")
  let assert Ok(fields) =
    json.parse(
      json.to_string(fixture.input),
      decode.dict(decode.string, wire.json_value_decoder()),
    )
  let assert Ok(decoder_input) = dict.get(fields, "decoderInput")
  let assert Ok(decoder_fields) =
    json.parse(
      json.to_string(decoder_input),
      decode.dict(decode.string, wire.json_value_decoder()),
    )
  list.each([False, True], fn(missing) {
    let decoder_fields = case missing {
      True -> dict.delete(decoder_fields, "deliveryPrefix")
      False ->
        dict.insert(
          decoder_fields,
          "deliveryPrefix",
          json.preprocessed_array([]),
        )
    }
    let input =
      fields
      |> dict.insert("decoderInput", json.object(dict.to_list(decoder_fields)))
      |> dict.to_list
      |> json.object
    runtime_fixture.read(input, session) |> expect.to_be_error()
  })
}
