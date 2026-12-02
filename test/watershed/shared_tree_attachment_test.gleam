import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import spillway/types
import test_support/expect
import watershed/channel
import watershed/handle
import watershed/runtime_core
import watershed/tree/fixtures
import watershed/tree/lifecycle_fixture
import watershed/tree/runtime_fixture
import watershed/wire
import watershed/wire/fluid_container
import watershed/wire/op as wire_op

pub fn shared_tree_live_channel_attachment_test() {
  lifecycle_fixture.assert_case("live-channel-attachment")
}

pub fn shared_tree_cross_datastore_tree_attachment_test() {
  lifecycle_fixture.assert_case("cross-datastore-attachment")
}

pub fn shared_tree_active_target_preflight_is_atomic_test() {
  lifecycle_fixture.assert_active_target_preflight("live-channel-attachment")
}

pub fn shared_tree_cross_datastore_map_attachment_test() {
  lifecycle_fixture.assert_scenario(
    "cross-datastore-attachment",
    "map-cross-datastore",
  )
}

pub fn shared_tree_cross_datastore_map_cycle_test() {
  lifecycle_fixture.assert_scenario("cross-datastore-attachment", "map-cycle")
}

pub fn shared_tree_detached_tree_raw_evidence_test() {
  lifecycle_fixture.assert_scenario("live-channel-attachment", "detached-tree")
}

pub fn shared_tree_completed_transaction_raw_evidence_test() {
  lifecycle_fixture.assert_scenario(
    "live-channel-attachment",
    "completed-transaction",
  )
}

pub fn shared_tree_cross_datastore_raw_evidence_test() {
  lifecycle_fixture.assert_scenario(
    "cross-datastore-attachment",
    "tree-cross-datastore",
  )
}

pub fn shared_tree_multiple_tree_identity_lifecycle_test() {
  lifecycle_fixture.assert_identity_replay("handle-transaction-branch")
}

pub fn shared_tree_handle_publication_boundary_replay_test() {
  lifecycle_fixture.assert_publication_replay("handle-transaction-branch")
}

pub fn shared_tree_handle_retained_gc_and_reload_test() {
  fixtures.assert_case("handle-retention", lifecycle_fixture.run_case(
    "handle-retention",
    _,
  ))
}

pub fn shared_tree_handle_publication_active_target_preflight_test() {
  lifecycle_fixture.assert_publication_active_target_preflight(
    "handle-transaction-branch",
  )
}

pub fn shared_tree_handle_transient_reference_publication_test() {
  lifecycle_fixture.assert_transient_reference_publication(
    "handle-transaction-branch",
  )
}

pub fn shared_tree_handle_publication_corrupt_last_dependency_test() {
  lifecycle_fixture.assert_publication_corrupt_last_dependency(
    "handle-transaction-branch",
  )
}

pub fn shared_tree_map_attachment_gc_outgoing_routes_test() {
  lifecycle_fixture.assert_map_attach_gc_routes("live-channel-attachment")
}

pub fn shared_tree_attachment_refuses_mismatched_attributes_atomically_test() {
  lifecycle_fixture.assert_mismatched_attach_attributes()
}

pub fn shared_tree_attachment_refuses_wrong_ack_snapshot_atomically_test() {
  lifecycle_fixture.assert_wrong_attach_ack_snapshot()
}

pub fn shared_tree_attachment_evidence_rejects_changed_snapshot_bytes_test() {
  lifecycle_fixture.assert_scenario_rejects_evidence_mutation(
    "cross-datastore-attachment",
    "map-cross-datastore",
    lifecycle_fixture.SnapshotBytes,
  )
}

pub fn shared_tree_attachment_evidence_rejects_changed_route_test() {
  lifecycle_fixture.assert_scenario_rejects_evidence_mutation(
    "cross-datastore-attachment",
    "map-cross-datastore",
    lifecycle_fixture.Route,
  )
}

pub fn shared_tree_attachment_evidence_rejects_changed_order_test() {
  lifecycle_fixture.assert_scenario_rejects_evidence_mutation(
    "cross-datastore-attachment",
    "map-cross-datastore",
    lifecycle_fixture.Order,
  )
}

pub fn shared_tree_attachment_evidence_rejects_changed_allocation_test() {
  lifecycle_fixture.assert_scenario_rejects_evidence_mutation(
    "cross-datastore-attachment",
    "map-cross-datastore",
    lifecycle_fixture.Allocation,
  )
}

pub fn shared_tree_attachment_evidence_rejects_changed_csn_test() {
  lifecycle_fixture.assert_scenario_rejects_evidence_mutation(
    "cross-datastore-attachment",
    "map-cross-datastore",
    lifecycle_fixture.ClientSequenceNumber,
  )
}

pub fn shared_tree_attachment_evidence_rejects_changed_group_metadata_test() {
  lifecycle_fixture.assert_scenario_rejects_evidence_mutation(
    "cross-datastore-attachment",
    "map-cross-datastore",
    lifecycle_fixture.GroupMetadata,
  )
}

pub fn shared_tree_attachment_refuses_unknown_final_dependency_atomically_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let before = fingerprint(core)
  let assert Ok(valid) = handle.reference_from_path("/D/root")
  let assert Ok(missing) = handle.reference_from_path("/missing/root")

  let assert Error(_) =
    runtime_core.prepare_attachments(core, "A/root", [valid, missing])
  fingerprint(core) |> expect.to_equal(before)
}

pub fn shared_tree_attachment_refuses_malformed_last_marker_atomically_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let before = fingerprint(core)
  let value =
    json.object([
      #("valid", handle.encode_handle("D/root")),
      #(
        "late",
        json.object([
          #("type", json.string("__fluid_handle__")),
          #("url", json.int(1)),
        ]),
      ),
    ])

  let assert Error(_) = runtime_core.set(core, "A/root", "bad", value)
  fingerprint(core) |> expect.to_equal(before)
}

pub fn shared_tree_attachment_refuses_nested_malformed_dependency_atomically_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "F")
  let malformed =
    json.object([
      #("valid", handle.encode_handle("F/root")),
      #(
        "late",
        json.object([
          #("type", json.string("__fluid_handle__")),
          #("url", json.int(1)),
        ]),
      ),
    ])
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "D/root", "nested", malformed)
  let before = fingerprint(core)

  let assert Error(runtime_core.ContainerOperationFailed(fluid_container.InvalidRoute(
    "handle dependencies",
    _,
  ))) =
    runtime_core.set(
      core,
      "A/root",
      "published",
      handle.encode_handle("D/root"),
    )
  fingerprint(core) |> expect.to_equal(before)
  dict.has_key(core.detached, "F/root") |> expect.to_be_true()
}

pub fn shared_tree_attachment_refuses_duplicate_identities_atomically_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let before = fingerprint(core)

  let assert Error(_) = runtime_core.create_detached_data_store(core, "D")
  let assert Error(_) = runtime_core.new_channel_address_in(core, "D", "root")
  let assert Error(_) = runtime_core.new_channel_address_in(core, "A", "root")
  fingerprint(core) |> expect.to_equal(before)
}

pub fn shared_tree_attachment_refuses_unsupported_package_identity_test() {
  wire_op.encode_datastore_attach(
    "D",
    ["unsupported"],
    [#("root", channel.MapSnapshot([]))],
    [],
  )
  |> expect.to_equal(
    Error(fluid_container.UnsupportedMessage(
      "unsupported declared datastore package",
    )),
  )
}

pub fn shared_tree_attachment_scopes_new_channel_addresses_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  runtime_core.new_channel_address_in(core, "D", "child")
  |> expect.to_equal(Ok("D/child"))
  let assert Error(_) =
    runtime_core.new_channel_address_in(core, "missing", "child")
  Nil
}

pub fn shared_tree_attachment_reconnect_resubmits_prepared_graph_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let assert Ok(#(core, _, [original])) =
    runtime_core.set(
      core,
      "A/root",
      "secondary",
      handle.encode_handle("D/root"),
    )
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected(
        "reconnected",
        [],
        core.last_seen_sequence_number,
      ),
    )
  let resubmit_csn = core.next_client_sequence_number
  let assert Ok(#(core, [outbound])) = runtime_core.resubmit(core)
  let assert Ok(batch) =
    fluid_container.decode(outbound.contents, outbound.metadata)
  list.length(batch.messages) |> expect.to_equal(3)
  list.length(core.in_flight) |> expect.to_equal(1)
  outbound.client_sequence_number
  |> expect.to_equal(resubmit_csn)
  outbound.reference_sequence_number
  |> expect.to_equal(original.reference_sequence_number)
  outbound.operation_type |> expect.to_equal(original.operation_type)
  json.to_string(original.contents)
  |> expect.to_equal(json.to_string(outbound.contents))
  let assert Some(original_metadata) = original.metadata
  let assert Some(outbound_metadata) = outbound.metadata
  json.to_string(original_metadata)
  |> expect.to_equal(json.to_string(outbound_metadata))
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected(
        "reconnected-again",
        [],
        core.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(core, [again])) = runtime_core.resubmit(core)
  json.to_string(again.contents)
  |> expect.to_equal(json.to_string(original.contents))
  again.metadata |> expect.to_equal(original.metadata)
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(core, sequenced(again, core.client_id, 3))
  core.in_flight |> expect.to_equal([])
  let assert Ok(value) = runtime_core.get(core, "A/root", "secondary")
  runtime_core.resolve_handle_address(core, value)
  |> expect.to_equal(Ok("D/root"))
}

pub fn shared_tree_attachment_reconnect_derives_unstamped_batch_identity_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let assert Ok(#(core, _, [_])) =
    runtime_core.set(
      core,
      "A/root",
      "secondary",
      handle.encode_handle("D/root"),
    )
  let assert [runtime_core.InFlightBatch(..) as pending] = core.in_flight
  let core =
    runtime_core.Core(..core, in_flight: [
      runtime_core.InFlightBatch(..pending, batch_id: None),
    ])
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected(
        "reconnected",
        [],
        core.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(core, [first])) = runtime_core.resubmit(core)
  let assert Some(metadata) = first.metadata
  json.parse(json.to_string(metadata), decode.at(["batchId"], decode.string))
  |> expect.to_equal(Ok("reader_[1]"))
  let assert Ok(batch) = fluid_container.decode(first.contents, first.metadata)
  let assert [fluid_container.ContainerMessage(_, 0, Some(metadata)), ..] =
    batch.messages
  json.parse(json.to_string(metadata), decode.at(["batchId"], decode.string))
  |> expect.to_equal(Ok("reader_[1]"))
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      runtime_fixture.connected(
        "reconnected-again",
        [],
        core.last_seen_sequence_number,
      ),
    )
  let assert Ok(#(core, [second])) = runtime_core.resubmit(core)
  first.contents |> expect.to_equal(second.contents)
  first.metadata |> expect.to_equal(second.metadata)
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(core, sequenced(second, core.client_id, 3))
  core.in_flight |> expect.to_equal([])
}

pub fn shared_tree_attachment_published_store_child_attaches_before_reference_test() {
  let writer =
    runtime_fixture.routed_core_for(
      "writer",
      "30000000-0000-4000-8000-000000000003",
    )
    |> expect.to_be_ok()
  let receiver =
    runtime_fixture.routed_core_for(
      "receiver",
      "40000000-0000-4000-8000-000000000004",
    )
    |> expect.to_be_ok()
  let assert Ok(writer) = runtime_core.create_detached_data_store(writer, "D")
  let #(writer, _, published) =
    runtime_core.set(writer, "A/root", "store", handle.encode_handle("D/root"))
    |> expect.to_be_ok()
  list.length(published) |> expect.to_equal(1)
  let assert [publish] = published
  let published = sequenced(publish, writer.client_id, 3)
  let #(writer, _) =
    runtime_core.handle_sequenced(writer, published) |> expect.to_be_ok()
  let #(receiver, _) =
    runtime_core.handle_sequenced(receiver, published) |> expect.to_be_ok()
  let assert Ok(writer) =
    runtime_core.create_detached(writer, "D/child", channel.InitMap)
  let #(writer, _, referenced) =
    runtime_core.set(writer, "A/root", "child", handle.encode_handle("D/child"))
    |> expect.to_be_ok()
  let assert [attach, reference] = referenced
  let assert Ok(attach_batch) =
    fluid_container.decode(attach.contents, attach.metadata)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelAttach(fluid_container.Route("D", "child"), _, _),
      0,
      _,
    ),
  ] = attach_batch.messages
  let assert Ok(reference_batch) =
    fluid_container.decode(reference.contents, reference.metadata)
  let assert [
    fluid_container.ContainerMessage(
      fluid_container.ChannelOperation(fluid_container.Route("A", "root"), _),
      0,
      _,
    ),
  ] = reference_batch.messages
  let #(receiver, _) =
    runtime_core.handle_sequenced(
      receiver,
      sequenced(attach, writer.client_id, 4),
    )
    |> expect.to_be_ok()
  let #(receiver, _) =
    runtime_core.handle_sequenced(
      receiver,
      sequenced(reference, writer.client_id, 5),
    )
    |> expect.to_be_ok()
  let assert Ok(value) = runtime_core.get(receiver, "A/root", "child")
  runtime_core.resolve_handle_address(receiver, value)
  |> expect.to_equal(Ok("D/child"))
  runtime_core.has_channel(writer, "D/child") |> expect.to_be_true()
}

pub fn shared_tree_attachment_retains_serialized_removed_binding_test() {
  let core = attachment_core()
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "D")
  let assert Ok(core) = runtime_core.create_detached_data_store(core, "F")
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "D/root", "right", handle.encode_handle("F/root"))
  let assert Ok(#(core, _, [_])) =
    runtime_core.set(core, "A/root", "left", handle.encode_handle("D/root"))
  let assert Ok(#(core, _, [_])) = runtime_core.delete(core, "D/root", "right")
  runtime_core.entries(core, "D/root") |> expect.to_equal([])
  runtime_core.has_channel(core, "F/root") |> expect.to_be_true()
  let assert Ok(references) = dict.get(core.bindings, "D/root")
  list.map(references, handle.reference_path)
  |> expect.to_equal(["/F/root"])
}

fn attachment_core() -> runtime_core.Core {
  runtime_fixture.routed_core() |> expect.to_be_ok()
}

fn fingerprint(core: runtime_core.Core) -> runtime_core.Core {
  core
}

fn sequenced(
  outbound: wire.OutboundOperation,
  client_id: String,
  sequence_number: Int,
) -> types.SequencedDocumentMessage(dynamic.Dynamic) {
  let assert Ok(contents) =
    json.parse(json.to_string(outbound.contents), decode.dynamic)
  let metadata = case outbound.metadata {
    None -> None
    Some(value) -> {
      let assert Ok(value) = json.parse(json.to_string(value), decode.dynamic)
      Some(value)
    }
  }
  types.SequencedDocumentMessage(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    minimum_sequence_number: 0,
    client_sequence_number: outbound.client_sequence_number,
    reference_sequence_number: outbound.reference_sequence_number,
    message_type: outbound.operation_type,
    contents: contents,
    metadata: metadata,
    server_metadata: None,
    origin: None,
    traces: None,
    timestamp: 1_700_000_000_000,
    data: None,
  )
}
