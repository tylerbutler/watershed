//// Tests for the pure connection state machine.
////
//// Covers the bootstrap subtleties pinned by the plan: the join-push
//// dedupe (checkpointSequenceNumber == SN of our own join, absent from
//// initialMessages), SN dedupe as a general invariant, fatal sequence
//// gaps, CSN/RSN stamping, and FIFO ack matching.

import watershed/tree/checked_test as checked

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect

import signet/types as token
import spillway/message
import spillway/sequencing
import spillway/summary
import spillway/types

import lattice_core/replica_id
import lattice_maps/or_map
import lattice_sequence/sequence.{After, Before}
import watershed/channel
import watershed/claims_kernel
import watershed/counter_kernel
import watershed/fluid_ids
import watershed/handle
import watershed/json_ot
import watershed/json_ot_kernel
import watershed/map_kernel.{Delete, Set, ValueChanged}
import watershed/or_map_kernel
import watershed/ot_client
import watershed/register_map_kernel
import watershed/rich_text_ot
import watershed/rich_text_ot_kernel
import watershed/runtime_core.{type Core}
import watershed/summary_policy
import watershed/text_crdt_kernel
import watershed/tree/runtime_fixture
import watershed/tree/types as tree_types
import watershed/wire
import watershed/wire/fluid_container
import watershed/wire/fluid_document
import watershed/wire/fluid_inbound
import watershed/wire/op as wire_op
import watershed/wire/summary_blob

const our_client_id = "default_dice_2"

const other_client_id = "default_dice_1"

const reconnect_client_id = "default_dice_9"

// ─────────────────────────────────────────────────────────────────────────────
// Fixture builders
// ─────────────────────────────────────────────────────────────────────────────

fn json_to_dynamic(value: Json) -> Dynamic {
  case json.parse(json.to_string(value), decode.dynamic) {
    Ok(dynamic_value) -> dynamic_value
    Error(_) -> panic as "fixture JSON failed to re-parse"
  }
}

fn map_operation_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: map_kernel.MapOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  channel_operation_message(
    address: "watershed/root",
    client_id: client_id,
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    operation: operation,
  )
}

fn channel_operation_message(
  address address: String,
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: map_kernel.MapOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_map_envelope(address, operation)),
    ),
  )
}

fn attach_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  snapshot snapshot: List(#(String, Json)),
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_attach(
        address,
        channel.MapSnapshot(snapshot),
      )),
    ),
  )
}

fn join_message(
  sequence_number sequence_number: Int,
  joining joining: String,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: None,
    sequence_number: sequence_number,
    client_sequence_number: -1,
    message_type: "join",
    contents: json_to_dynamic(
      json.object([#("clientId", json.string(joining))]),
    ),
  )
}

fn sequenced_message(
  client_id client_id: option.Option(String),
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  message_type message_type: String,
  contents contents: Dynamic,
) -> types.SequencedDocumentMessage(Dynamic) {
  types.SequencedDocumentMessage(
    client_id: client_id,
    sequence_number: sequence_number,
    minimum_sequence_number: 0,
    client_sequence_number: client_sequence_number,
    reference_sequence_number: 0,
    message_type: message_type,
    contents: contents,
    metadata: None,
    server_metadata: None,
    origin: None,
    traces: None,
    timestamp: 0,
    data: None,
  )
}

fn connected_message(
  initial_messages initial_messages: List(
    types.SequencedDocumentMessage(Dynamic),
  ),
  checkpoint checkpoint: Int,
) -> message.ConnectedMessage(Dynamic) {
  message.ConnectedMessage(
    claims: token.TokenClaims(
      document_id: "dice",
      scopes: [token.DocRead, token.DocWrite],
      tenant_id: "default",
      user: token.User(id: "user-2", properties: dict.new()),
      issued_at: 0,
      expiration: 0,
      version: "1.0",
      jti: None,
    ),
    client_id: our_client_id,
    existing: True,
    max_message_size: 16_000,
    mode: types.WriteMode,
    service_configuration: types.ServiceConfiguration(
      block_size: 65_536,
      max_message_size: 16_000,
      noop_time_frequency: None,
      noop_count_frequency: None,
    ),
    initial_clients: [],
    initial_messages: initial_messages,
    initial_signals: [],
    supported_versions: ["^0.1.0"],
    supported_features: dict.new(),
    version: "^0.1.0",
    timestamp: None,
    checkpoint_sequence_number: Some(checkpoint),
    epoch: None,
    relay_service_agent: None,
    summary_context: None,
  )
}

fn bootstrap(
  initial_messages initial_messages: List(
    types.SequencedDocumentMessage(Dynamic),
  ),
  checkpoint checkpoint: Int,
) -> Core {
  case
    runtime_core.bootstrap(
      connected_message(initial_messages, checkpoint),
      summary: None,
    )
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) ->
      panic as "expected bootstrap to complete without catch-up"
    Error(_) -> panic as "expected bootstrap to succeed"
  }
}

/// A `connect_document_success` for a reconnect, i.e. with a fresh
/// server-assigned client_id and the checkpoint of the new join.
fn reconnect_connected(
  client_id client_id: String,
  checkpoint checkpoint: Int,
) -> message.ConnectedMessage(Dynamic) {
  let base = connected_message([], checkpoint)
  message.ConnectedMessage(..base, client_id: client_id)
}

fn echo_outbound(
  client_id: String,
  outbound: wire.OutboundOperation,
  sequence: Int,
) -> types.SequencedDocumentMessage(Dynamic) {
  let base =
    sequenced_message(
      Some(client_id),
      sequence,
      outbound.client_sequence_number,
      outbound.operation_type,
      json_to_dynamic(outbound.contents),
    )
  types.SequencedDocumentMessage(
    ..base,
    reference_sequence_number: outbound.reference_sequence_number,
    metadata: option.map(outbound.metadata, json_to_dynamic),
  )
}

fn apply(
  core: Core,
  sequenced: types.SequencedDocumentMessage(Dynamic),
) -> #(Core, List(map_kernel.MapEvent)) {
  case runtime_core.handle_sequenced(core, with_pending_rsn(core, sequenced)) {
    Ok(#(core, ingested)) -> #(core, root_events(ingested.events))
    Error(error) -> panic as string.inspect(error)
  }
}

fn apply_tagged(
  core: Core,
  sequenced: types.SequencedDocumentMessage(Dynamic),
) -> #(Core, List(#(String, channel.ChannelEvent))) {
  case runtime_core.handle_sequenced(core, with_pending_rsn(core, sequenced)) {
    Ok(#(core, ingested)) -> #(core, ingested.events)
    Error(_) -> panic as "expected handle_sequenced to succeed"
  }
}

fn apply_summary(
  core: Core,
  sequenced: types.SequencedDocumentMessage(Dynamic),
) -> #(Core, List(runtime_core.RuntimeEvent)) {
  case runtime_core.handle_sequenced(core, sequenced) {
    Ok(#(core, ingested)) -> #(core, ingested.runtime_events)
    Error(_) -> panic as "expected handle_sequenced to succeed"
  }
}

fn ingest(
  core: Core,
  sequenced: types.SequencedDocumentMessage(Dynamic),
) -> #(Core, List(map_kernel.MapEvent), option.Option(Int)) {
  case runtime_core.handle_sequenced(core, with_pending_rsn(core, sequenced)) {
    Ok(#(core, ingested)) -> #(
      core,
      root_events(ingested.events),
      ingested.request_operations_from,
    )
    Error(_) -> panic as "expected handle_sequenced to succeed"
  }
}

fn with_pending_rsn(
  core: Core,
  sequenced: types.SequencedDocumentMessage(Dynamic),
) -> types.SequencedDocumentMessage(Dynamic) {
  case sequenced.client_id, core.in_flight {
    Some(client),
      [
        runtime_core.InFlightBatch(
          client_id: pending_client,
          reference_sequence_number: rsn,
          ..,
        ),
        ..
      ]
      if client == pending_client
    ->
      types.SequencedDocumentMessage(
        ..sequenced,
        reference_sequence_number: rsn,
      )
    _, _ -> sequenced
  }
}

fn pending_items(core: Core) -> List(runtime_core.InFlight) {
  list.flat_map(core.in_flight, fn(entry) {
    case entry {
      runtime_core.InFlightBatch(pending: pending, ..) -> pending
      _ -> panic as "in-flight entry is not an outer submission"
    }
  })
}

fn root_events(
  events: List(#(String, channel.ChannelEvent)),
) -> List(map_kernel.MapEvent) {
  list.filter_map(events, fn(entry) {
    case entry {
      #("watershed/root", channel.MapEvent(event)) -> Ok(event)
      _ -> Error(Nil)
    }
  })
}

fn root_summary(
  sequence_number: Int,
  entries: List(#(String, Json)),
) -> runtime_core.Summary {
  runtime_core.Summary(
    sequence_number: sequence_number,
    channels: [
      #("watershed/root", channel.MapSnapshot(entries)),
    ],
    members: [],
  )
}

fn root_get(core: Core, key: String) -> Result(Json, Nil) {
  runtime_core.get(core, "watershed/root", key)
}

fn root_has(core: Core, key: String) -> Bool {
  runtime_core.has(core, "watershed/root", key)
}

fn root_size(core: Core) -> Int {
  runtime_core.size(core, "watershed/root")
}

fn root_entries(core: Core) -> List(#(String, Json)) {
  runtime_core.entries(core, "watershed/root")
}

fn rich_text_ot_document(raw: String) -> rich_text_ot.Document {
  let assert Ok(document) = rich_text_ot.parse_document(raw)
  document
}

fn rich_text_ot_delta(raw: String) -> rich_text_ot.Delta {
  let assert Ok(delta) = rich_text_ot.parse_delta(raw)
  delta
}

fn rich_text_ot_operation_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  operation operation: rich_text_ot_kernel.RichTextOtWireOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_channel_envelope(
        address,
        channel.RichTextOtOperation(operation),
      )),
    ),
  )
}

fn attached_rich_text_ot_core() -> Core {
  let summary =
    runtime_core.Summary(
      sequence_number: 1,
      channels: [
        #("watershed/root", channel.MapSnapshot([])),
        #(
          "watershed/rich",
          channel.RichTextOtWindowSnapshot(
            ot_client.Window(rich_text_ot.empty_document(), 0, 1, []),
          ),
        ),
      ],
      members: [],
    )
  case
    runtime_core.bootstrap(connected_message([], 1), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected rich-text summary bootstrap to complete"
  }
}

pub fn issue30_json_reconnect_sends_current_context_test() -> Nil {
  issue30_send_context(channel.InitJsonOt, True, False)
}

pub fn issue30_rich_reconnect_sends_current_context_test() -> Nil {
  issue30_send_context(channel.InitRichTextOt, True, False)
}

pub fn issue30_json_queued_send_uses_current_context_test() -> Nil {
  issue30_send_context(channel.InitJsonOt, False, False)
}

pub fn issue30_rich_queued_send_uses_current_context_test() -> Nil {
  issue30_send_context(channel.InitRichTextOt, False, False)
}

pub fn issue30_json_grouped_reconnect_uses_current_context_test() -> Nil {
  issue30_send_context(channel.InitJsonOt, True, True)
}

pub fn issue30_rich_grouped_reconnect_uses_current_context_test() -> Nil {
  issue30_send_context(channel.InitRichTextOt, True, True)
}

fn issue30_send_context(
  init: channel.ChannelInit,
  reconnect: Bool,
  grouped: Bool,
) -> Nil {
  let kind = channel.init_type(init)
  let state = case kind {
    channel.JsonOtChannel ->
      channel.JsonOtState(json_ot_kernel.from_value(json_ot.VArray([])))
    _ -> channel.new(init, replica: our_client_id)
  }

  let core =
    runtime_core.bootstrap(
      connected_message([], 0),
      summary: Some(
        runtime_core.Summary(
          0,
          [
            #("watershed/root", channel.MapSnapshot([])),
            #(
              "watershed/ot",
              channel.attach_snapshot(state) |> expect.to_be_ok(),
            ),
          ],
          [],
        ),
      ),
    )
    |> expect.to_be_ok()
  let assert runtime_core.Complete(core) = core
  let assert #(core, _, [sent]) =
    case kind {
      channel.JsonOtChannel ->
        runtime_core.submit_json_ot(core, "watershed/ot", [
          json_ot.list_insert([json_ot.Index(0)], json_ot.VString("L")),
        ])
      _ ->
        runtime_core.submit_rich_text_ot(
          core,
          "watershed/ot",
          rich_text_ot_delta("[{\"insert\":\"L\"}]"),
        )
    }
    |> expect.to_be_ok()
  let #(core, sent) = case grouped {
    True -> {
      let #(core, _, other) = root_set(core, "other", json.int(1))
      let assert #(core, [combined]) =
        runtime_core.coalesce_outbound_operations(core, [sent, other])
        |> expect.to_be_ok()
      #(core, combined)
    }
    False -> #(core, sent)
  }
  let remote = case kind {
    channel.JsonOtChannel ->
      channel.JsonOtOperation(
        json_ot_kernel.JsonOtWireOperation(0, [
          json_ot.list_insert([json_ot.Index(0)], json_ot.VString("R")),
        ]),
      )
    _ ->
      channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
        0,
        rich_text_ot_delta("[{\"insert\":\"R\"}]"),
      ))
  }
  let message =
    sequenced_message(
      Some(other_client_id),
      1,
      1,
      "op",
      json_to_dynamic(
        wire_op.encode_channel_envelope("watershed/ot", remote)
        |> expect.to_be_ok(),
      ),
    )
  let message =
    types.SequencedDocumentMessage(..message, minimum_sequence_number: 1)
  let #(core, _) =
    runtime_core.handle_sequenced(core, message) |> expect.to_be_ok()
  let #(core, outbound, reference, client) = case reconnect {
    True -> {
      let core =
        runtime_core.adopt_reconnect(
          core,
          reconnect_connected(reconnect_client_id, 2),
        )
        |> expect.to_be_ok()
      let join = join_message(2, reconnect_client_id)
      let #(core, _) =
        apply(
          core,
          types.SequencedDocumentMessage(..join, minimum_sequence_number: 1),
        )
      let #(core, outbound) = runtime_core.resubmit(core) |> expect.to_be_ok()
      #(core, outbound, 2, reconnect_client_id)
    }
    False -> {
      let #(core, outbound) =
        runtime_core.coalesce_outbound_operations(core, [sent])
        |> expect.to_be_ok()
      #(core, outbound, 1, our_client_id)
    }
  }
  let assert [resent] = outbound
  sent.reference_sequence_number |> expect.to_equal(0)
  resent.reference_sequence_number |> expect.to_equal(reference)
  let expected = case kind {
    channel.JsonOtChannel ->
      channel.JsonOtOperation(
        json_ot_kernel.JsonOtWireOperation(reference, [
          json_ot.list_insert([json_ot.Index(1)], json_ot.VString("L")),
        ]),
      )
    _ ->
      channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
        reference,
        rich_text_ot_delta("[{\"retain\":1},{\"insert\":\"L\"}]"),
      ))
  }
  let encoded =
    wire_op.outbound_channel_operation("watershed/ot", 1, reference, expected)
    |> expect.to_be_ok()
  let batch =
    fluid_container.decode(resent.contents, resent.metadata)
    |> expect.to_be_ok()
  let message =
    list.find(batch.messages, fn(item) {
      case item.kind {
        fluid_container.ChannelOperation(
          fluid_container.Route("watershed", "ot"),
          _,
        ) -> True
        _ -> False
      }
    })
    |> expect.to_be_ok()
  let assert fluid_container.ChannelOperation(_, contents) = message.kind
  let expected_batch =
    fluid_container.decode(encoded.contents, encoded.metadata)
    |> expect.to_be_ok()
  let assert [
    fluid_container.ContainerMessage(
      kind: fluid_container.ChannelOperation(_, expected_contents),
      ..,
    ),
  ] = expected_batch.messages
  wire.json_semantically_equal(contents, expected_contents)
  |> expect.to_be_true()
  let acknowledged = echo_outbound(client, resent, reference + 1)
  let #(core, _) =
    apply_tagged(
      core,
      types.SequencedDocumentMessage(..acknowledged, minimum_sequence_number: 1),
    )
  case kind {
    channel.JsonOtChannel ->
      runtime_core.json_ot_view(core, "watershed/ot")
      |> expect.to_equal(
        Ok(json_ot.VArray([json_ot.VString("R"), json_ot.VString("L")])),
      )
    _ ->
      runtime_core.rich_text_ot_view(core, "watershed/ot")
      |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"RL\"}]")))
  }
}

pub fn issue30_legacy_summary_requires_a_sufficient_window_test() -> Nil {
  list.each(
    [
      channel.JsonOtSnapshot(json_ot.VArray([])),
      channel.RichTextOtSnapshot(rich_text_ot.empty_document()),
    ],
    fn(snapshot) {
      let restored =
        runtime_core.bootstrap(
          connected_message([], 1),
          summary: Some(
            runtime_core.Summary(
              1,
              [
                #("watershed/root", channel.MapSnapshot([])),
                #("watershed/ot", snapshot),
              ],
              [],
            ),
          ),
        )
      case restored {
        Error(runtime_core.ChannelBoundaryFailed(channel.UnsupportedOtWindow(_))) ->
          Nil
        _ -> panic as "legacy OT summary must refuse a required pre-head window"
      }
    },
  )
}

pub fn issue30_fix1_native_bootstrap_preserves_captured_floor_test() -> Nil {
  list.each([False, True], fn(rich) {
    let initial = case rich {
      True -> channel.RichTextOtSnapshot(rich_text_ot.empty_document())
      False -> channel.JsonOtSnapshot(json_ot.VArray([]))
    }
    let assert runtime_core.Complete(core) =
      runtime_core.bootstrap(
        connected_message([], 0),
        summary: Some(
          runtime_core.Summary(
            0,
            [
              #("watershed/root", channel.MapSnapshot([])),
              #("watershed/ot", initial),
            ],
            [],
          ),
        ),
      )
      |> expect.to_be_ok()
    let #(core, _) = apply(core, issue30_remote_message(rich, 1, 0, 0, "A"))
    let next = issue30_remote_message(rich, 2, 1, 1, "B")
    let #(core, _) =
      apply(
        core,
        types.SequencedDocumentMessage(..next, minimum_sequence_number: 1),
      )
    let core =
      list.fold([3, 4, 5, 6, 7], core, fn(core, sequence) {
        let #(core, _) =
          apply(
            core,
            types.SequencedDocumentMessage(
              ..join_message(sequence, "peer-" <> int.to_string(sequence)),
              minimum_sequence_number: int.min(sequence - 1, 5),
            ),
          )
        core
      })
    let summary =
      runtime_core.Summary(
        7,
        runtime_core.summary_channels(core) |> expect.to_be_ok(),
        runtime_core.summary_members(core),
      )
    let assert runtime_core.Complete(restored) =
      runtime_core.bootstrap(connected_message([], 7), summary: Some(summary))
      |> expect.to_be_ok()
    restored.minimum_sequence_number |> expect.to_equal(5)
    runtime_core.summary_channels(restored)
    |> expect.to_equal(Ok(summary.channels))
  })
}

pub fn issue30_fix1_native_bootstrap_rejects_inconsistent_floors_test() -> Nil {
  let summary =
    runtime_core.Summary(
      7,
      [
        #("watershed/root", channel.MapSnapshot([])),
        #(
          "watershed/json",
          channel.JsonOtWindowSnapshot(
            ot_client.Window(json_ot.VArray([]), 5, 7, []),
          ),
        ),
        #(
          "watershed/rich",
          channel.RichTextOtWindowSnapshot(
            ot_client.Window(rich_text_ot.empty_document(), 6, 7, []),
          ),
        ),
      ],
      [],
    )
  runtime_core.bootstrap(connected_message([], 7), summary: Some(summary))
  |> expect.to_be_error()
  Nil
}

pub fn issue30_json_summary_bootstrap_replays_prehead_tail_test() -> Nil {
  issue30_summary_bootstrap(False)
}

pub fn issue30_rich_summary_bootstrap_replays_prehead_tail_test() -> Nil {
  issue30_summary_bootstrap(True)
}

fn issue30_summary_bootstrap(rich: Bool) -> Nil {
  let initial = case rich {
    True -> channel.RichTextOtSnapshot(rich_text_ot.empty_document())
    False -> channel.JsonOtSnapshot(json_ot.VArray([]))
  }
  let assert runtime_core.Complete(core) =
    runtime_core.bootstrap(
      connected_message([], 0),
      summary: Some(
        runtime_core.Summary(
          0,
          [
            #("watershed/root", channel.MapSnapshot([])),
            #("watershed/ot", initial),
          ],
          [],
        ),
      ),
    )
    |> expect.to_be_ok()
  let #(core, _) = apply(core, join_message(1, "peer"))
  let #(core, _) = apply(core, issue30_remote_message(rich, 2, 0, 0, "A"))
  let #(core, _) = apply(core, join_message(3, "third"))
  let #(core, _) = apply(core, issue30_remote_message(rich, 4, 0, 0, "B"))
  let #(core, _) = apply(core, join_message(5, "fourth"))
  let summary =
    runtime_core.Summary(
      5,
      runtime_core.summary_channels(core) |> expect.to_be_ok(),
      runtime_core.summary_members(core),
    )
  let assert runtime_core.Complete(restored) =
    runtime_core.bootstrap(
      connected_message([issue30_remote_message(rich, 6, 0, 0, "C")], 6),
      summary: Some(summary),
    )
    |> expect.to_be_ok()
  case rich {
    True ->
      runtime_core.rich_text_ot_view(restored, "watershed/ot")
      |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"ABC\"}]")))
    False ->
      runtime_core.json_ot_view(restored, "watershed/ot")
      |> expect.to_equal(
        Ok(json_ot.VArray(list.map(["A", "B", "C"], json_ot.VString))),
      )
  }
  let next = issue30_remote_message(rich, 7, 6, 3, "D")
  let #(restored, _) =
    apply(
      restored,
      types.SequencedDocumentMessage(..next, minimum_sequence_number: 5),
    )
  let snapshot =
    runtime_core.summary_channels(restored)
    |> expect.to_be_ok()
    |> list.find(fn(pair) { pair.0 == "watershed/ot" })
    |> expect.to_be_ok()
  let window =
    channel.encode_snapshot(snapshot.1)
    |> expect.to_be_ok()
    |> json.to_string()
  json.parse(window, decode.at(["windowFloor"], decode.int))
  |> expect.to_equal(Ok(5))
  json.parse(
    window,
    decode.at(
      ["history"],
      decode.list(decode.at(["sequenceNumber"], decode.int)),
    ),
  )
  |> expect.to_equal(Ok([6, 7]))
}

fn issue30_remote_message(
  rich: Bool,
  sequence: Int,
  reference: Int,
  position: Int,
  value: String,
) -> types.SequencedDocumentMessage(Dynamic) {
  issue30_remote_message_at(
    "watershed/ot",
    rich,
    sequence,
    reference,
    position,
    value,
  )
}

fn issue30_remote_message_at(
  address: String,
  rich: Bool,
  sequence: Int,
  reference: Int,
  position: Int,
  value: String,
) -> types.SequencedDocumentMessage(Dynamic) {
  let operation = case rich {
    True ->
      channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
        reference,
        rich_text_ot_delta(
          "["
          <> case position {
            0 -> ""
            _ -> "{\"retain\":" <> int.to_string(position) <> "},"
          }
          <> "{\"insert\":\""
          <> value
          <> "\"}]",
        ),
      ))
    False ->
      channel.JsonOtOperation(
        json_ot_kernel.JsonOtWireOperation(reference, [
          json_ot.list_insert([json_ot.Index(position)], json_ot.VString(value)),
        ]),
      )
  }
  let message =
    sequenced_message(
      Some(other_client_id),
      sequence,
      sequence,
      "op",
      json_to_dynamic(
        wire_op.encode_channel_envelope(address, operation)
        |> expect.to_be_ok(),
      ),
    )
  types.SequencedDocumentMessage(
    ..message,
    reference_sequence_number: reference,
  )
}

pub fn issue30_mixed_tree_ot_reconnect_preserves_both_edits_test() -> Nil {
  list.each([False, True], fn(rich) {
    let core = runtime_fixture.routed_core() |> expect.to_be_ok()
    let initial = case rich {
      True -> channel.RichTextOtSnapshot(rich_text_ot.empty_document())
      False -> channel.JsonOtSnapshot(json_ot.VArray([]))
    }
    let attach =
      wire.OutboundOperation(
        1,
        2,
        "op",
        wire_op.encode_attach("A/ot", initial) |> expect.to_be_ok(),
        None,
      )
    let #(core, _) =
      runtime_core.handle_sequenced(
        core,
        echo_outbound(other_client_id, attach, 3),
      )
      |> expect.to_be_ok()
    let assert #(core, _, [tree]) =
      runtime_core.submit_tree_edits(core, "A/_C", [
        tree_types.SetField(["title"], tree_types.StringValue("pending")),
      ])
      |> expect.to_be_ok()
    let assert #(core, _, [ot]) =
      case rich {
        True ->
          runtime_core.submit_rich_text_ot(
            core,
            "A/ot",
            rich_text_ot_delta("[{\"insert\":\"L\"}]"),
          )
        False ->
          runtime_core.submit_json_ot(core, "A/ot", [
            json_ot.list_insert([json_ot.Index(0)], json_ot.VString("L")),
          ])
      }
      |> expect.to_be_ok()
    let assert #(core, [grouped]) =
      runtime_core.coalesce_outbound_operations(core, [tree, ot])
      |> expect.to_be_ok()
    let #(core, _) =
      runtime_core.handle_sequenced(
        core,
        issue30_remote_message_at("A/ot", rich, 4, 3, 0, "R"),
      )
      |> expect.to_be_ok()
    let core =
      runtime_core.adopt_reconnect(
        core,
        runtime_fixture.connected("reader-next", [], 4),
      )
      |> expect.to_be_ok()
    let assert #(core, [resent]) =
      runtime_core.resubmit(runtime_core.go_live(core))
      |> expect.to_be_ok()
    let original =
      fluid_container.decode(grouped.contents, grouped.metadata)
      |> expect.to_be_ok()
    let batch =
      fluid_container.decode(resent.contents, resent.metadata)
      |> expect.to_be_ok()
    batch.grouped |> expect.to_be_true()
    list.length(batch.messages)
    |> expect.to_equal(list.length(original.messages))
    let message =
      list.find(batch.messages, fn(message) {
        case message.kind {
          fluid_container.ChannelOperation(fluid_container.Route("A", "ot"), _) ->
            True
          _ -> False
        }
      })
      |> expect.to_be_ok()
    let assert fluid_container.ChannelOperation(_, contents) = message.kind
    let expected = case rich {
      True ->
        wire_op.encode_rich_text_ot_operation(
          rich_text_ot_kernel.RichTextOtWireOperation(
            4,
            rich_text_ot_delta("[{\"retain\":1},{\"insert\":\"L\"}]"),
          ),
        )
      False ->
        wire_op.encode_json_ot_operation(
          json_ot_kernel.JsonOtWireOperation(4, [
            json_ot.list_insert([json_ot.Index(1)], json_ot.VString("L")),
          ]),
        )
    }
    wire.json_semantically_equal(contents, expected) |> expect.to_be_true()
    resent.reference_sequence_number |> expect.to_equal(4)
    let #(core, _) =
      runtime_core.handle_sequenced(
        core,
        echo_outbound("reader-next", resent, 5),
      )
      |> expect.to_be_ok()
    core.in_flight |> expect.to_equal([])
    runtime_core.tree_read(core, "A/_C", ["title"])
    |> expect.to_equal(Ok(Some(tree_types.StringValue("pending"))))
    case rich {
      True ->
        runtime_core.rich_text_ot_view(core, "A/ot")
        |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"RL\"}]")))
      False ->
        runtime_core.json_ot_view(core, "A/ot")
        |> expect.to_equal(
          Ok(json_ot.VArray([json_ot.VString("R"), json_ot.VString("L")])),
        )
    }
  })
}

pub fn issue30_summary_captures_global_head_and_confirmed_window_test() -> Nil {
  let core = attached_rich_text_ot_core()
  let message =
    rich_text_ot_operation_message(
      other_client_id,
      2,
      1,
      "watershed/rich",
      rich_text_ot_kernel.RichTextOtWireOperation(
        1,
        rich_text_ot_delta("[{\"insert\":\"R\"}]"),
      ),
    )
  let #(core, _) =
    runtime_core.handle_sequenced(core, message) |> expect.to_be_ok()
  let #(core, _) = apply(core, join_message(3, "other"))
  let #(core, _, _) =
    runtime_core.submit_rich_text_ot(
      core,
      "watershed/rich",
      rich_text_ot_delta("[{\"retain\":1},{\"insert\":\"local\"}]"),
    )
    |> expect.to_be_ok()
  let snapshots = runtime_core.summary_channels(core) |> expect.to_be_ok()
  let snapshot =
    list.find(snapshots, fn(pair) { pair.0 == "watershed/rich" })
    |> expect.to_be_ok()
  let raw =
    channel.encode_snapshot(snapshot.1) |> expect.to_be_ok() |> json.to_string()
  json.parse(raw, decode.at(["headSequenceNumber"], decode.int))
  |> expect.to_equal(Ok(3))
  json.parse(raw, decode.at(["windowFloor"], decode.int))
  |> expect.to_equal(Ok(0))
  json.parse(raw, decode.at(["document"], json_ot.decoder()))
  |> expect.to_equal(
    Ok(json_ot.VArray([json_ot.VObject([#("insert", json_ot.VString("R"))])])),
  )
  json.parse(
    raw,
    decode.at(
      ["history"],
      decode.list(decode.at(["sequenceNumber"], decode.int)),
    ),
  )
  |> expect.to_equal(Ok([2]))
}

fn root_set(
  core: Core,
  key: String,
  value: Json,
) -> #(Core, List(map_kernel.MapEvent), wire.OutboundOperation) {
  case runtime_core.set(core, "watershed/root", key, value) {
    Ok(#(core, events, [outbound])) -> #(core, root_events(events), outbound)
    Ok(_) -> panic as "expected exactly one outbound op"
    Error(_) -> panic as "expected root set to succeed"
  }
}

fn root_delete(
  core: Core,
  key: String,
) -> #(Core, List(map_kernel.MapEvent), wire.OutboundOperation) {
  case runtime_core.delete(core, "watershed/root", key) {
    Ok(#(core, events, [outbound])) -> #(core, root_events(events), outbound)
    Ok(_) -> panic as "expected exactly one outbound op"
    Error(_) -> panic as "expected root delete to succeed"
  }
}

/// An outbound operation's contents, fully decoded for comparison: channel
/// operation payloads are stage-two decoded against the map grammar first, then
/// the counter grammar (the operation-type tags are disjoint, so this is
/// unambiguous).
type DecodedOperation {
  DecodedAttach(address: String, snapshot: channel.Snapshot)
  DecodedChannelOperation(address: String, operation: channel.ChannelOperation)
}

fn decode_outbound_contents(
  operation: wire.OutboundOperation,
) -> DecodedOperation {
  case json.parse(json.to_string(operation.contents), decode.dynamic) {
    Error(_) -> panic as "failed to re-parse outbound contents"
    Ok(dynamic_value) ->
      case wire_op.decode_operation_contents(dynamic_value) {
        Ok(wire_op.AttachOperation(address, snapshot)) ->
          DecodedAttach(address: address, snapshot: snapshot)
        Ok(wire_op.ChannelOperation(address, contents)) ->
          case
            decode.run(
              contents,
              checked.value(wire_op.channel_operation_decoder(
                channel.MapChannel,
              )),
            ),
            decode.run(
              contents,
              checked.value(wire_op.channel_operation_decoder(
                channel.CounterChannel,
              )),
            ),
            decode.run(
              contents,
              checked.value(wire_op.channel_operation_decoder(
                channel.OrMapChannel,
              )),
            ),
            decode.run(
              contents,
              checked.value(wire_op.channel_operation_decoder(
                channel.RegisterMapChannel,
              )),
            ),
            decode.run(
              contents,
              checked.value(wire_op.channel_operation_decoder(
                channel.ClaimsChannel,
              )),
            ),
            decode.run(
              contents,
              checked.value(wire_op.channel_operation_decoder(
                channel.TextCrdtChannel,
              )),
            )
          {
            Ok(operation), _, _, _, _, _ ->
              DecodedChannelOperation(address: address, operation: operation)
            _, Ok(operation), _, _, _, _ ->
              DecodedChannelOperation(address: address, operation: operation)
            _, _, Ok(operation), _, _, _ ->
              DecodedChannelOperation(address: address, operation: operation)
            _, _, _, Ok(operation), _, _ ->
              DecodedChannelOperation(address: address, operation: operation)
            _, _, _, _, Ok(operation), _ ->
              DecodedChannelOperation(address: address, operation: operation)
            _, _, _, _, _, Ok(operation) ->
              DecodedChannelOperation(address: address, operation: operation)
            Error(_), Error(_), Error(_), Error(_), Error(_), Error(_) ->
              panic as "failed to decode outbound op contents"
          }
        Error(_) -> panic as "failed to decode outbound contents"
      }
  }
}

fn expect_error(
  result: Result(#(Core, runtime_core.Ingested), runtime_core.CoreError),
  check: fn(runtime_core.CoreError) -> Bool,
) -> Nil {
  case result {
    Error(core_error) ->
      case check(core_error) {
        True -> Nil
        False -> panic as "unexpected CoreError variant"
      }
    Ok(_) -> panic as "expected a CoreError"
  }
}

/// True when the core error reports that a sequenced acknowledgement did not
/// match the in-flight operation that it must acknowledge. The match names
/// every `CoreError` variant, so a new variant does not silently satisfy the
/// tests that use this predicate.
fn is_ack_mismatch(core_error: runtime_core.CoreError) -> Bool {
  case core_error {
    runtime_core.AckMismatch(_) -> True
    runtime_core.BadOperationContents(_)
    | runtime_core.UnsupportedJsonOtHistory(..)
    | runtime_core.UnsupportedJsonOtSubmission(..)
    | runtime_core.InboundFailed(..)
    | runtime_core.HistoryGap(_)
    | runtime_core.UnknownChannel(..)
    | runtime_core.DuplicateAttach(..)
    | runtime_core.WrongChannelType(..)
    | runtime_core.OrMapModeMismatch(..)
    | runtime_core.OrMapOperationFailed(..)
    | runtime_core.TaskNotAssigned(..)
    | runtime_core.DirectoryOperationFailed(..)
    | runtime_core.SequenceCrdtOperationFailed(..)
    | runtime_core.GCounterOperationFailed(..)
    | runtime_core.TextCrdtOperationFailed(..)
    | runtime_core.BadSummaryChannel(..)
    | runtime_core.BadBootstrapSeed(..)
    | runtime_core.ContainerOperationFailed(..)
    | runtime_core.ChannelBoundaryFailed(..)
    | runtime_core.LwwRegisterOperationFailed(..)
    | runtime_core.LwwMapOperationFailed(..)
    | runtime_core.TreeOperationFailed(..)
    | runtime_core.EmptyTreeEditBatch -> False
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Bootstrap
// ─────────────────────────────────────────────────────────────────────────────

pub fn bootstrap_empty_document_test() -> Nil {
  // Fresh document: no history, checkpoint is the SN of our own join.
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  core.client_id |> expect.to_equal(our_client_id)
  core.last_seen_sequence_number |> expect.to_equal(1)
  core.next_client_sequence_number |> expect.to_equal(1)
  root_entries(core) |> expect.to_equal([])
}

pub fn bootstrap_replays_initial_messages_test() -> Nil {
  let history = [
    join_message(sequence_number: 1, joining: other_client_id),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      operation: Set("die", json.int(4)),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 3,
      client_sequence_number: 2,
      operation: Set("count", json.int(9)),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 4,
      client_sequence_number: 3,
      operation: Delete("count"),
    ),
  ]
  let core = bootstrap(initial_messages: history, checkpoint: 5)

  root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
  root_has(core, "count") |> expect.to_be_false()
  core.last_seen_sequence_number |> expect.to_equal(5)
}

pub fn bootstrap_truncated_history_requests_prefix_test() -> Nil {
  // A document with more operations than the server's in-band history window:
  // `initialMessages` starts above SN 1, so the prefix (SN 1..2) must be
  // fetched from the deltas REST endpoint before bootstrap can complete.
  let truncated = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 3,
      client_sequence_number: 1,
      operation: Set("die", json.int(4)),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 4,
      client_sequence_number: 2,
      operation: Set("count", json.int(9)),
    ),
  ]

  let #(core, checkpoint) = case
    runtime_core.bootstrap(connected_message(truncated, 5), summary: None)
  {
    Ok(runtime_core.MissingPrefix(core, checkpoint, from, to)) -> {
      // Nothing replayed yet, so the fetch range is the full missing prefix
      // (from exclusive, to inclusive) and the checkpoint is deferred.
      from |> expect.to_equal(0)
      to |> expect.to_equal(2)
      checkpoint |> expect.to_equal(5)
      core.last_seen_sequence_number |> expect.to_equal(0)
      #(core, checkpoint)
    }
    Ok(runtime_core.Complete(_)) | Error(_) ->
      panic as "expected bootstrap to request the missing prefix"
  }

  // Resuming with the fetched prefix drains the buffered suffix, applies the
  // checkpoint, and completes with the full history's state.
  let prefix = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 1,
      client_sequence_number: 1,
      operation: Set("count", json.int(1)),
    ),
    join_message(sequence_number: 2, joining: other_client_id),
  ]
  case
    runtime_core.resume_bootstrap(core, checkpoint: checkpoint, deltas: prefix)
  {
    Ok(runtime_core.Complete(core)) -> {
      core.last_seen_sequence_number |> expect.to_equal(5)
      root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
      root_get(core, "count") |> expect.to_equal(Ok(json.int(9)))
    }
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected resume_bootstrap to complete"
  }
}

pub fn resume_bootstrap_pages_large_gaps_test() -> Nil {
  // The deltas endpoint caps each response, so a wide gap closes over several
  // rounds: each partial page must advance `from` and re-request the rest.
  let tail = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 6,
      client_sequence_number: 3,
      operation: Set("last", json.int(6)),
    ),
  ]
  let #(core, checkpoint) = case
    runtime_core.bootstrap(connected_message(tail, 7), summary: None)
  {
    Ok(runtime_core.MissingPrefix(core, checkpoint, from, to)) -> {
      from |> expect.to_equal(0)
      to |> expect.to_equal(5)
      #(core, checkpoint)
    }
    Ok(runtime_core.Complete(_)) | Error(_) ->
      panic as "expected bootstrap to request the missing prefix"
  }

  // First page covers only SN 1..3 of the requested 1..5.
  let first_page =
    list.map([1, 2, 3], fn(sequence_number) {
      map_operation_message(
        client_id: other_client_id,
        sequence_number: sequence_number,
        client_sequence_number: sequence_number,
        operation: Set(
          "k" <> int.to_string(sequence_number),
          json.int(sequence_number),
        ),
      )
    })
  let #(core, checkpoint) = case
    runtime_core.resume_bootstrap(
      core,
      checkpoint: checkpoint,
      deltas: first_page,
    )
  {
    Ok(runtime_core.MissingPrefix(core, checkpoint, from, to)) -> {
      // Progress recorded: the next round asks for just the remainder.
      from |> expect.to_equal(3)
      to |> expect.to_equal(5)
      #(core, checkpoint)
    }
    Ok(runtime_core.Complete(_)) | Error(_) ->
      panic as "expected a second catch-up round"
  }

  let second_page =
    list.map([4, 5], fn(sequence_number) {
      map_operation_message(
        client_id: other_client_id,
        sequence_number: sequence_number,
        client_sequence_number: sequence_number,
        operation: Set(
          "k" <> int.to_string(sequence_number),
          json.int(sequence_number),
        ),
      )
    })
  case
    runtime_core.resume_bootstrap(
      core,
      checkpoint: checkpoint,
      deltas: second_page,
    )
  {
    Ok(runtime_core.Complete(core)) -> {
      core.last_seen_sequence_number |> expect.to_equal(7)
      root_get(core, "last") |> expect.to_equal(Ok(json.int(6)))
      root_get(core, "k4") |> expect.to_equal(Ok(json.int(4)))
      root_size(core) |> expect.to_equal(6)
    }
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected resume_bootstrap to complete after paging"
  }
}

pub fn resume_bootstrap_without_progress_is_fatal_test() -> Nil {
  // A catch-up round that advances nothing means the server's storage is
  // genuinely missing the range: fail loudly rather than diverge or spin.
  let tail = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 4,
      client_sequence_number: 1,
      operation: Set("die", json.int(4)),
    ),
  ]
  let #(core, checkpoint) = case
    runtime_core.bootstrap(connected_message(tail, 5), summary: None)
  {
    Ok(runtime_core.MissingPrefix(core, checkpoint, _, _)) -> #(
      core,
      checkpoint,
    )
    Ok(runtime_core.Complete(_)) | Error(_) ->
      panic as "expected bootstrap to request the missing prefix"
  }

  case runtime_core.resume_bootstrap(core, checkpoint: checkpoint, deltas: []) {
    Error(runtime_core.HistoryGap(_)) -> Nil
    Error(_) -> panic as "expected HistoryGap, got another CoreError"
    Ok(_) -> panic as "expected an empty catch-up round to be fatal"
  }
}

pub fn bootstrap_from_summary_truncated_deltas_requests_prefix_test() -> Nil {
  // A summarized document whose post-summary history outgrew the in-band
  // window: the summary seeds SN 100, but the served deltas start at 105, so
  // the fetch range must start at the summary's sequence number.
  let summary = root_summary(100, [#("die", json.int(4))])
  let tail = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 105,
      client_sequence_number: 9,
      operation: Set("post", json.int(1)),
    ),
  ]
  case
    runtime_core.bootstrap(connected_message(tail, 106), summary: Some(summary))
  {
    Ok(runtime_core.MissingPrefix(_, checkpoint, from, to)) -> {
      from |> expect.to_equal(100)
      to |> expect.to_equal(104)
      checkpoint |> expect.to_equal(106)
    }
    Ok(runtime_core.Complete(_)) | Error(_) ->
      panic as "expected summary bootstrap to request the missing prefix"
  }
}

pub fn summary_from_blob_takes_the_load_point_from_the_blob_test() -> Nil {
  // The load point is the SN the blob's *contents* were captured at, which is
  // the only number that describes the state being seeded. The server's
  // `summaryContext` reports the summarize operation's own SN — assigned after
  // the upload, so at or past the capture point — and using it would claim the
  // seeded state is newer than it is.
  let blob =
    summary_blob.SummaryBlob(sequence_number: 5, members: [1, 2], channels: [
      summary_blob.ChannelSnapshot(
        address: "watershed/root",
        snapshot: channel.MapSnapshot([#("die", json.int(4))]),
      ),
    ])

  let summary = runtime_core.summary_from_blob(blob)
  summary.sequence_number |> expect.to_equal(5)
  summary.channels
  |> expect.to_equal([
    #("watershed/root", channel.MapSnapshot([#("die", json.int(4))])),
  ])
  // The roster is checkpoint state like any snapshot, and rides along with it.
  summary.members |> expect.to_equal([1, 2])
}

pub fn bootstrap_from_summary_replays_the_upload_window_test() -> Nil {
  // The hazard this pins: a summary blob captured at SN 5 whose pointer the
  // server recorded at SN 8, because peers kept writing while the blob
  // uploaded. Seeding from the pointer would set `last_seen_sequence_number` to
  // 8 with the served history starting at 9 — contiguous, no gap detected, and
  // operations 6-8 silently lost. Seeding from the blob's own SN makes the same
  // window a visible prefix that the catch-up path fills.
  let summary = root_summary(5, [#("die", json.int(4))])
  let tail = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 9,
      client_sequence_number: 4,
      operation: Set("tail", json.int(1)),
    ),
  ]

  let #(core, checkpoint) = case
    runtime_core.bootstrap(connected_message(tail, 9), summary: Some(summary))
  {
    Ok(runtime_core.MissingPrefix(core, checkpoint, from, to)) -> {
      // Exactly the upload window, and nothing wider.
      from |> expect.to_equal(5)
      to |> expect.to_equal(8)
      #(core, checkpoint)
    }
    Ok(runtime_core.Complete(_)) | Error(_) ->
      panic as "expected the upload window to surface as a missing prefix"
  }

  // The operations sequenced during the upload, as the catch-up fetch would
  // serve them. One of them deletes a key the summary captured, so a client
  // that skipped the window would be visibly, not just subtly, wrong.
  let window = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 6,
      client_sequence_number: 1,
      operation: Set("during", json.int(1)),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 7,
      client_sequence_number: 2,
      operation: Delete("die"),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 8,
      client_sequence_number: 3,
      operation: Set("also", json.int(2)),
    ),
  ]

  let core = case
    runtime_core.resume_bootstrap(core, checkpoint: checkpoint, deltas: window)
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected the catch-up round to complete the bootstrap"
  }

  root_has(core, "die") |> expect.to_be_false()
  root_get(core, "during") |> expect.to_equal(Ok(json.int(1)))
  root_get(core, "also") |> expect.to_equal(Ok(json.int(2)))
  // The tail buffered during the gap drains once the prefix lands.
  root_get(core, "tail") |> expect.to_equal(Ok(json.int(1)))
  core.last_seen_sequence_number |> expect.to_equal(9)
}

pub fn bootstrap_from_summary_seeds_and_applies_deltas_test() -> Nil {
  // A summarized document: the summary captures {die: 4} as of SN 5, and the
  // post-summary deltas (initialMessages) start at SN 6. Bootstrap must seed
  // the kernel from the summary and replay only the deltas on top — no gap.
  let summary = root_summary(5, [#("die", json.int(4))])
  let deltas = [
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 6,
      client_sequence_number: 1,
      operation: Set("count", json.int(9)),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 7,
      client_sequence_number: 2,
      operation: Delete("die"),
    ),
  ]
  let core = case
    runtime_core.bootstrap(connected_message(deltas, 8), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to succeed"
  }

  // Seeded from the summary, then the deltas applied: die deleted, count added.
  root_has(core, "die") |> expect.to_be_false()
  root_get(core, "count") |> expect.to_equal(Ok(json.int(9)))
  core.last_seen_sequence_number |> expect.to_equal(8)
}

pub fn bootstrap_from_summary_no_deltas_test() -> Nil {
  // A freshly summarized document with no post-summary operations: the state is
  // exactly the summary, seen as of the summary's sequence number.
  let summary =
    root_summary(5, [
      #("a", json.int(1)),
      #("b", json.int(2)),
    ])
  let core = case
    runtime_core.bootstrap(connected_message([], 5), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to succeed"
  }

  root_entries(core)
  |> expect.to_equal([#("a", json.int(1)), #("b", json.int(2))])
  core.last_seen_sequence_number |> expect.to_equal(5)
  // The confirmed entries a fresh summarize would capture round-trip exactly.
  checked.value(runtime_core.summary_channels(core))
  |> expect.to_equal([
    #(
      "watershed/root",
      channel.MapSnapshot([#("a", json.int(1)), #("b", json.int(2))]),
    ),
  ])
}

pub fn bootstrap_dedupes_own_join_push_test() -> Nil {
  // The join for our own client arrives as a separate operation push right
  // after connect_document_success, with SN == checkpointSequenceNumber. It
  // must dedupe without disturbing state.
  let core = bootstrap(initial_messages: [], checkpoint: 3)

  let #(core, events) =
    apply(core, join_message(sequence_number: 3, joining: our_client_id))
  events |> expect.to_equal([])
  core.last_seen_sequence_number |> expect.to_equal(3)

  // The stream continues seamlessly after the deduped push.
  let #(core, _) =
    apply(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 1,
        operation: Set("die", json.int(6)),
      ),
    )
  root_get(core, "die") |> expect.to_equal(Ok(json.int(6)))
}

// ─────────────────────────────────────────────────────────────────────────────
// Inbound ordering
// ─────────────────────────────────────────────────────────────────────────────

pub fn already_seen_operations_are_dropped_test() -> Nil {
  let history = [
    join_message(sequence_number: 1, joining: other_client_id),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      operation: Set("die", json.int(4)),
    ),
  ]
  let core = bootstrap(initial_messages: history, checkpoint: 3)

  // Catch-up overlap re-delivers SN 2; the value must not double-apply and
  // no events may leak.
  let #(core, events) =
    apply(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("die", json.int(999)),
      ),
    )
  events |> expect.to_equal([])
  root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
}

pub fn sequence_gap_buffers_and_requests_catch_up_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  // An operation past the next expected SN is buffered, not applied, and the
  // first such operation asks the runtime to requestOps from the last
  // contiguous SN.
  let #(core, events, request_operations_from) =
    ingest(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 5,
        client_sequence_number: 1,
        operation: Set("die", json.int(4)),
      ),
    )
  events |> expect.to_equal([])
  request_operations_from |> expect.to_equal(Some(1))
  root_has(core, "die") |> expect.to_be_false()
  core.last_seen_sequence_number |> expect.to_equal(1)

  // A further out-of-order operation extends the buffer without re-requesting.
  let #(core, _, request_operations_from) =
    ingest(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 2,
        operation: Set("count", json.int(9)),
      ),
    )
  request_operations_from |> expect.to_equal(None)
  core.last_seen_sequence_number |> expect.to_equal(1)

  // The missing operations (SN 2, 3) arrive; the buffer drains contiguously and
  // the catch-up completes with events for every applied operation.
  let #(core, _, request_operations_from) =
    ingest(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 3,
        operation: Set("a", json.int(1)),
      ),
    )
  request_operations_from |> expect.to_equal(None)
  core.last_seen_sequence_number |> expect.to_equal(2)

  let #(core, _, request_operations_from) =
    ingest(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 3,
        client_sequence_number: 4,
        operation: Set("b", json.int(2)),
      ),
    )
  // SN 3 applies, then buffered SN 4 and SN 5 drain in one go.
  core.last_seen_sequence_number |> expect.to_equal(5)
  request_operations_from |> expect.to_equal(None)
  root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
  root_get(core, "count") |> expect.to_equal(Ok(json.int(9)))
  root_get(core, "a") |> expect.to_equal(Ok(json.int(1)))
  root_get(core, "b") |> expect.to_equal(Ok(json.int(2)))
}

pub fn system_messages_only_advance_sequence_number_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  // join contents ({clientId: ...}) would fail the map envelope decoder,
  // proving type routing happens before contents decoding.
  let #(core, events) =
    apply(core, join_message(sequence_number: 2, joining: "someone"))
  events |> expect.to_equal([])
  core.last_seen_sequence_number |> expect.to_equal(2)
}

pub fn unknown_address_operations_are_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  let foreign =
    sequenced_message(
      client_id: Some(other_client_id),
      sequence_number: 2,
      client_sequence_number: 1,
      message_type: "op",
      contents: json_to_dynamic(
        expect.to_be_ok(wire_op.encode_map_envelope(
          "watershed/other-map",
          Set("die", json.int(4)),
        )),
      ),
    )
  runtime_core.handle_sequenced(core, foreign)
  |> expect_error(fn(core_error) {
    core_error
    == runtime_core.UnknownChannel(
      address: "watershed/other-map",
      sequence_number: 2,
    )
  })
}

pub fn undecodable_operation_contents_are_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  let garbage =
    sequenced_message(
      client_id: Some(other_client_id),
      sequence_number: 2,
      client_sequence_number: 1,
      message_type: "op",
      contents: json_to_dynamic(json.object([#("bogus", json.bool(True))])),
    )
  let assert Error(runtime_core.InboundFailed(
    Some(_),
    2,
    fluid_inbound.ContainerFailure(_),
  )) = runtime_core.handle_sequenced(core, garbage)
  Nil
}

// ─────────────────────────────────────────────────────────────────────────────
// Outbound stamping + ack round-trip
// ─────────────────────────────────────────────────────────────────────────────

pub fn local_operations_stamp_client_sequence_number_and_reference_sequence_number_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 7)

  let #(core, events, first) = root_set(core, "die", json.int(4))
  let #(core, _, second) = root_delete(core, "missing")

  events
  |> expect.to_equal([
    ValueChanged(
      key: "die",
      previous_value: None,
      value: Some(json.int(4)),
      local: True,
    ),
  ])
  first.client_sequence_number |> expect.to_equal(1)
  first.reference_sequence_number |> expect.to_equal(7)
  second.client_sequence_number |> expect.to_equal(2)
  core.next_client_sequence_number |> expect.to_equal(3)
  root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
}

pub fn singleton_dds_write_is_one_outer_submission_test() {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, outbound) = root_set(core, "one", json.int(1))
  let assert [
    runtime_core.InFlightBatch(
      client_id: client_id,
      client_sequence_number: csn,
      reference_sequence_number: rsn,
      grouped: False,
      batch_id: None,
      items: [fluid_container.ChannelOperation(route, _)],
      pending: [runtime_core.InFlightOperation(address: "watershed/root", ..)],
    ),
  ] = core.in_flight
  client_id |> expect.to_equal(our_client_id)
  csn |> expect.to_equal(outbound.client_sequence_number)
  rsn |> expect.to_equal(outbound.reference_sequence_number)
  route |> expect.to_equal(fluid_container.Route("watershed", "root"))
}

pub fn ack_commits_pending_without_events_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "die", json.int(4))

  // Server sequences our operation and echoes it back with our client id and
  // client sequence number.
  let #(core, events) =
    apply(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("die", json.int(4)),
      ),
    )

  // Ack transparency: no events, view unchanged, queue drained.
  events |> expect.to_equal([])
  root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
  core.in_flight |> expect.to_equal([])
}

pub fn acks_match_fifo_across_multiple_operations_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "a", json.int(1))
  let #(core, _, _) = root_set(core, "b", json.int(2))

  let #(core, _) =
    apply(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("a", json.int(1)),
      ),
    )
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 2,
      address: "watershed/root",
      operation: channel.MapOperation(Set("b", json.int(2))),
      meta: channel.NoMeta,
    ),
  ])

  let #(core, _) =
    apply(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("b", json.int(2)),
      ),
    )
  core.in_flight |> expect.to_equal([])
}

pub fn ack_with_wrong_client_sequence_number_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "die", json.int(4))

  runtime_core.handle_sequenced(
    core,
    map_operation_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 9,
      operation: Set("die", json.int(4)),
    ),
  )
  |> expect_error(is_ack_mismatch)
}

pub fn ack_with_empty_in_flight_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  runtime_core.handle_sequenced(
    core,
    map_operation_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      operation: Set("die", json.int(4)),
    ),
  )
  |> expect_error(is_ack_mismatch)
}

pub fn ack_with_wrong_shape_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "die", json.int(4))

  runtime_core.handle_sequenced(
    core,
    map_operation_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      operation: Delete("die"),
    ),
  )
  |> expect_error(is_ack_mismatch)
}

pub fn ack_with_same_key_but_forged_value_is_fatal_test() {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "key", json.string("original"))
  let forged =
    map_operation_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      operation: Set("key", json.string("forged")),
    )
  runtime_core.handle_sequenced(core, with_pending_rsn(core, forged))
  |> expect.to_equal(
    Error(runtime_core.AckMismatch(
      "outer submission does not match pending items",
    )),
  )
  pending_items(core)
  |> list.length
  |> expect.to_equal(1)
}

pub fn ack_with_wrong_outer_reference_is_fatal_test() {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "key", json.int(1))
  let forged =
    map_operation_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      operation: Set("key", json.int(1)),
    )
  runtime_core.handle_sequenced(core, forged)
  |> expect.to_equal(
    Error(runtime_core.AckMismatch(
      "outer submission does not match pending items",
    )),
  )
  pending_items(core) |> list.length |> expect.to_equal(1)
}

// ─────────────────────────────────────────────────────────────────────────────
// Optimistic interleaving
// ─────────────────────────────────────────────────────────────────────────────

pub fn pending_local_set_masks_remote_then_converges_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "die", json.int(6))

  // Remote write raced ahead of ours; it is masked by our pending set.
  let #(core, events) =
    apply(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("die", json.int(2)),
      ),
    )
  events |> expect.to_equal([])
  root_get(core, "die") |> expect.to_equal(Ok(json.int(6)))

  // Our operation sequences after it (LWW): converged view keeps our value.
  let #(core, _) =
    apply(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 1,
        operation: Set("die", json.int(6)),
      ),
    )
  root_get(core, "die") |> expect.to_equal(Ok(json.int(6)))
  core.in_flight |> expect.to_equal([])
}

// ─────────────────────────────────────────────────────────────────────────────
// Reconnect: reconcile + resubmit
// ─────────────────────────────────────────────────────────────────────────────

pub fn reconnect_reconciles_then_resubmits_test() -> Nil {
  // Two local operations are in flight when the connection drops.
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "a", json.int(1))
  let #(core, _, _) = root_set(core, "b", json.int(2))

  // Reconnect: fresh client_id, and the server assigned SN 2 to operation "a"
  // under the OLD id while we were disconnected, so the new join lands at SN 3.
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 3),
    )
  core.client_id |> expect.to_equal(reconnect_client_id)
  // Kernel + in-flight survive the reconnect; only the id changed.
  core.last_seen_sequence_number |> expect.to_equal(1)

  // Catch-up replays operation "a" under the OLD client id: it reconciles (acks
  // the head) rather than double-applying, and emits no events.
  let #(core, events, request_operations_from) =
    ingest(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("a", json.int(1)),
      ),
    )
  events |> expect.to_equal([])
  request_operations_from |> expect.to_equal(None)
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 2,
      address: "watershed/root",
      operation: channel.MapOperation(Set("b", json.int(2))),
      meta: channel.NoMeta,
    ),
  ])

  // Our own new join advances last_seen to the checkpoint.
  let #(core, _) =
    apply(core, join_message(sequence_number: 3, joining: reconnect_client_id))
  core.last_seen_sequence_number |> expect.to_equal(3)

  // Resubmit the survivor with a fresh CSN under the new client id.
  let #(core, outbound) = expect.to_be_ok(runtime_core.resubmit(core))
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: reconnect_client_id,
      client_sequence_number: 1,
      address: "watershed/root",
      operation: channel.MapOperation(Set("b", json.int(2))),
      meta: channel.NoMeta,
    ),
  ])
  core.next_client_sequence_number |> expect.to_equal(2)
  case outbound {
    [operation] -> {
      operation.client_sequence_number |> expect.to_equal(1)
      operation.reference_sequence_number |> expect.to_equal(3)
    }
    _ -> panic as "expected exactly one resubmitted op"
  }

  // The resubmitted operation finally acks under the new client id; nothing is
  // lost or duplicated.
  let #(core, _) =
    apply(
      core,
      echo_outbound(
        reconnect_client_id,
        expect.to_be_ok(list.first(outbound)),
        4,
      ),
    )
  core.in_flight |> expect.to_equal([])
  root_get(core, "a") |> expect.to_equal(Ok(json.int(1)))
  root_get(core, "b") |> expect.to_equal(Ok(json.int(2)))
}

pub fn reconnect_with_all_operations_reconciled_resubmits_nothing_test() -> Nil {
  // The whole in-flight batch was sequenced-but-not-broadcast before the drop
  // (the nack-prefix hazard); catch-up must ack all of it, resubmit none.
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "a", json.int(1))
  let #(core, _, _) = root_set(core, "b", json.int(2))

  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 4),
    )

  let #(core, _, _) =
    ingest(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("a", json.int(1)),
      ),
    )
  let #(core, _, _) =
    ingest(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("b", json.int(2)),
      ),
    )
  let #(core, _) =
    apply(core, join_message(sequence_number: 4, joining: reconnect_client_id))

  core.in_flight |> expect.to_equal([])
  let #(core, outbound) = expect.to_be_ok(runtime_core.resubmit(core))
  outbound |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  root_get(core, "a") |> expect.to_equal(Ok(json.int(1)))
  root_get(core, "b") |> expect.to_equal(Ok(json.int(2)))
}

pub fn reconnect_applies_missed_delta_from_others_test() -> Nil {
  // Changes other clients made while we were offline must surface as events.
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 3),
    )

  let #(core, events, _) =
    ingest(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        operation: Set("x", json.string("y")),
      ),
    )
  events
  |> expect.to_equal([
    ValueChanged(
      key: "x",
      previous_value: None,
      value: Some(json.string("y")),
      local: False,
    ),
  ])
  root_get(core, "x") |> expect.to_equal(Ok(json.string("y")))

  let #(core, _) =
    apply(core, join_message(sequence_number: 3, joining: reconnect_client_id))
  let #(_, outbound) = expect.to_be_ok(runtime_core.resubmit(core))
  outbound |> expect.to_equal([])
}

pub fn resubmit_restamps_in_flight_in_order_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 5)
  let #(core, _, _) = root_set(core, "a", json.int(1))
  let #(core, _, _) = root_set(core, "b", json.int(2))
  let #(core, _, _) = root_delete(core, "a")

  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 9),
    )
  let #(core, outbound) = expect.to_be_ok(runtime_core.resubmit(core))

  // Fresh sequential CSNs, new client id, order preserved, RSN = last_seen.
  core.next_client_sequence_number |> expect.to_equal(4)
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: reconnect_client_id,
      client_sequence_number: 1,
      address: "watershed/root",
      operation: channel.MapOperation(Set("a", json.int(1))),
      meta: channel.NoMeta,
    ),
    runtime_core.InFlightOperation(
      client_id: reconnect_client_id,
      client_sequence_number: 2,
      address: "watershed/root",
      operation: channel.MapOperation(Set("b", json.int(2))),
      meta: channel.NoMeta,
    ),
    runtime_core.InFlightOperation(
      client_id: reconnect_client_id,
      client_sequence_number: 3,
      address: "watershed/root",
      operation: channel.MapOperation(Delete("a")),
      meta: channel.NoMeta,
    ),
  ])
  list.length(outbound) |> expect.to_equal(3)
  case outbound {
    [first, ..] -> {
      first.client_sequence_number |> expect.to_equal(1)
      first.reference_sequence_number |> expect.to_equal(5)
    }
    [] -> panic as "expected resubmitted ops"
  }
}

pub fn reconnect_preserves_logical_batch_identity_across_connections_test() {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _, _) = root_set(core, "pending", json.int(7))
  let core =
    runtime_core.adopt_reconnect(core, reconnect_connected("first", 1))
    |> expect.to_be_ok
  let assert #(core, [first]) = runtime_core.resubmit(core) |> expect.to_be_ok
  first.client_sequence_number |> expect.to_equal(1)
  let identity =
    Some(json.object([#("batchId", json.string("default_dice_2_[1]"))]))
  first.metadata |> expect.to_equal(identity)

  let core =
    runtime_core.adopt_reconnect(core, reconnect_connected("second", 1))
    |> expect.to_be_ok
  let assert #(core, [second]) = runtime_core.resubmit(core) |> expect.to_be_ok
  second.client_sequence_number |> expect.to_equal(1)
  second.metadata |> expect.to_equal(identity)
  let core =
    runtime_core.adopt_reconnect(core, reconnect_connected("second", 1))
    |> expect.to_be_ok
  core.next_client_sequence_number |> expect.to_equal(2)
  let #(core, _) = apply(core, echo_outbound("second", second, 2))
  core.in_flight |> expect.to_equal([])
  root_get(core, "pending") |> expect.to_equal(Ok(json.int(7)))
}

pub fn remote_attach_creates_channel_and_subsequent_operations_apply_with_tagged_events_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  let child_snapshot = [#("a", json.int(1))]
  let #(core, attach_events) =
    apply_tagged(
      core,
      attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/child",
        snapshot: child_snapshot,
      ),
    )
  attach_events |> expect.to_equal([])
  runtime_core.entries(core, "watershed/child")
  |> expect.to_equal(child_snapshot)

  let #(core, events) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/child",
        client_id: other_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("b", json.int(2)),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/child",
      channel.MapEvent(ValueChanged(
        key: "b",
        previous_value: None,
        value: Some(json.int(2)),
        local: False,
      )),
    ),
  ])
  runtime_core.get(core, "watershed/child", "b")
  |> expect.to_equal(Ok(json.int(2)))
}

pub fn duplicate_attach_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/child",
        snapshot: [],
      ),
    )

  runtime_core.handle_sequenced(
    core,
    attach_message(
      client_id: other_client_id,
      sequence_number: 3,
      client_sequence_number: 2,
      address: "watershed/child",
      snapshot: [],
    ),
  )
  |> expect_error(fn(core_error) {
    core_error
    == runtime_core.DuplicateAttach(
      address: "watershed/child",
      sequence_number: 3,
    )
  })
}

pub fn detached_edits_produce_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok

  case runtime_core.set(core, "watershed/child", "a", json.int(1)) {
    Ok(#(core, events, outbound)) -> {
      events
      |> expect.to_equal([
        #(
          "watershed/child",
          channel.MapEvent(ValueChanged(
            key: "a",
            previous_value: None,
            value: Some(json.int(1)),
            local: True,
          )),
        ),
      ])
      outbound |> expect.to_equal([])
      core.in_flight |> expect.to_equal([])
      runtime_core.get(core, "watershed/child", "a")
      |> expect.to_equal(Ok(json.int(1)))
    }
    Error(_) -> panic as "expected detached edit to succeed"
  }
}

pub fn detached_rich_text_ot_submit_updates_view_and_tags_event_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/rich", channel.InitRichTextOt)
    |> expect.to_be_ok
  let delta = rich_text_ot_delta("[{\"insert\":\"A\"}]")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.submit_rich_text_ot(core, "watershed/rich", delta)

  events
  |> expect.to_equal([
    #(
      "watershed/rich",
      channel.RichTextOtEvent(rich_text_ot_kernel.RichTextOtChanged(delta, True)),
    ),
  ])
  outbound |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.rich_text_ot_view(core, "watershed/rich")
  |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"A\"}]")))
}

pub fn attached_rich_text_ot_submit_buffers_and_ack_promotes_through_collect_test() -> Nil {
  let core = attached_rich_text_ot_core()
  let first = rich_text_ot_delta("[{\"insert\":\"A\"}]")
  let second = rich_text_ot_delta("[{\"retain\":1},{\"insert\":\"B\"}]")

  let assert Ok(#(core, local_events, [outbound])) =
    runtime_core.submit_rich_text_ot(core, "watershed/rich", first)
  outbound.client_sequence_number |> expect.to_equal(1)
  local_events
  |> expect.to_equal([
    #(
      "watershed/rich",
      channel.RichTextOtEvent(rich_text_ot_kernel.RichTextOtChanged(first, True)),
    ),
  ])

  let assert Ok(#(core, buffered_events, [])) =
    runtime_core.submit_rich_text_ot(core, "watershed/rich", second)
  buffered_events
  |> expect.to_equal([
    #(
      "watershed/rich",
      channel.RichTextOtEvent(rich_text_ot_kernel.RichTextOtChanged(
        second,
        True,
      )),
    ),
  ])
  runtime_core.rich_text_ot_view(core, "watershed/rich")
  |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"AB\"}]")))

  let assert Ok(#(core, ingested)) =
    runtime_core.handle_sequenced(
      core,
      with_pending_rsn(
        core,
        rich_text_ot_operation_message(
          client_id: our_client_id,
          sequence_number: 2,
          client_sequence_number: 1,
          address: "watershed/rich",
          operation: rich_text_ot_kernel.RichTextOtWireOperation(1, first),
        ),
      ),
    )
  let assert [promoted] = ingested.outbound
  promoted.client_sequence_number |> expect.to_equal(2)
  promoted.reference_sequence_number |> expect.to_equal(2)
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 2,
      address: "watershed/rich",
      operation: channel.RichTextOtOperation(
        rich_text_ot_kernel.RichTextOtWireOperation(2, second),
      ),
      meta: channel.NoMeta,
    ),
  ])
}

pub fn remote_rich_text_ot_submit_tags_nonlocal_event_test() -> Nil {
  let core = attached_rich_text_ot_core()
  let delta = rich_text_ot_delta("[{\"insert\":\"remote\"}]")
  let assert Ok(#(core, ingested)) =
    runtime_core.handle_sequenced(
      core,
      rich_text_ot_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/rich",
        operation: rich_text_ot_kernel.RichTextOtWireOperation(1, delta),
      ),
    )

  ingested.events
  |> expect.to_equal([
    #(
      "watershed/rich",
      channel.RichTextOtEvent(rich_text_ot_kernel.RichTextOtChanged(
        delta,
        False,
      )),
    ),
  ])
  runtime_core.rich_text_ot_view(core, "watershed/rich")
  |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"remote\"}]")))
}

pub fn rich_text_ot_submit_reports_type_and_algebra_errors_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  runtime_core.submit_rich_text_ot(
    core,
    "watershed/root",
    rich_text_ot_delta("[{\"insert\":\"A\"}]"),
  )
  |> expect.to_equal(
    Error(runtime_core.WrongChannelType(
      "watershed/root",
      expected: channel.RichTextOtChannel,
      actual: channel.MapChannel,
    )),
  )

  let core =
    runtime_core.create_detached(core, "watershed/rich", channel.InitRichTextOt)
    |> expect.to_be_ok
  runtime_core.submit_rich_text_ot(
    core,
    "watershed/rich",
    rich_text_ot_delta("[{\"delete\":1}]"),
  )
  |> expect.to_equal(
    Error(runtime_core.AckMismatch(
      "RichTextOt invalid apply: documents may contain inserts only",
    )),
  )
}

pub fn handle_set_emits_recursive_attach_post_order_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let core =
    runtime_core.create_detached(core, "watershed/grand", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/grand", "g", json.int(1))
  let assert Ok(#(core, _, [])) =
    runtime_core.set(
      core,
      "watershed/child",
      "ref",
      handle.encode_handle("watershed/grand"),
    )

  let assert Ok(#(core, events, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "child",
      handle.encode_handle("watershed/child"),
    )

  events
  |> expect.to_equal([
    #(
      "watershed/root",
      channel.MapEvent(ValueChanged(
        key: "child",
        previous_value: None,
        value: Some(handle.encode_handle("watershed/child")),
        local: True,
      )),
    ),
  ])
  list.map(outbound, decode_outbound_contents)
  |> expect.to_equal([
    DecodedAttach(
      address: "watershed/grand",
      snapshot: channel.MapSnapshot([#("g", json.int(1))]),
    ),
    DecodedAttach(
      address: "watershed/child",
      snapshot: channel.MapSnapshot([
        #("ref", handle.encode_handle("watershed/grand")),
      ]),
    ),
    DecodedChannelOperation(
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "child",
        handle.encode_handle("watershed/child"),
      )),
    ),
  ])
  runtime_core.has_channel(core, "watershed/child") |> expect.to_be_true()
  runtime_core.has_channel(core, "watershed/grand") |> expect.to_be_true()
}

pub fn issue27_coalescing_keeps_client_sequence_reservations_test() -> Nil {
  list.each([False, True], fn(reserve_summary) {
    let core = bootstrap(initial_messages: [], checkpoint: 1)
    let core =
      runtime_core.create_detached(core, "watershed/child", channel.InitMap)
      |> expect.to_be_ok
    let assert Ok(#(core, _, attachments)) =
      runtime_core.set(
        core,
        "watershed/root",
        "child",
        handle.encode_handle("watershed/child"),
      )
    let #(core, _, edit) = root_set(core, "after", json.int(7))
    let #(core, proposal) = case reserve_summary {
      False -> #(core, None)
      True -> {
        let #(core, proposal) =
          runtime_core.build_summarize(
            core,
            handle: "tree",
            message: "summary",
            reference_sequence_number: 1,
          )
        #(core, Some(proposal))
      }
    }
    let reserved = core.next_client_sequence_number
    let assert Ok(#(core, [grouped])) =
      runtime_core.coalesce_outbound_operations(
        core,
        list.append(attachments, [edit]),
      )
    core.next_client_sequence_number |> expect.to_equal(reserved)
    let server =
      sequencing.client_join(sequencing.from_checkpoint(1, 0), our_client_id, 1)
    let assignment =
      sequencing.assign_sequence_number(
        server,
        our_client_id,
        grouped.client_sequence_number,
        grouped.reference_sequence_number,
      )
      |> expect.to_be_ok
    let #(core, _) =
      apply(core, echo_outbound(our_client_id, grouped, assignment.assigned_sn))
    core.in_flight |> expect.to_equal([])
    root_get(core, "after") |> expect.to_equal(Ok(json.int(7)))
    let #(core, server) = case proposal {
      None -> #(core, assignment.state)
      Some(proposal) -> {
        let published =
          sequencing.assign_sequence_number(
            assignment.state,
            our_client_id,
            proposal.client_sequence_number,
            proposal.reference_sequence_number,
          )
          |> expect.to_be_ok
        let #(core, _) =
          apply(
            core,
            echo_outbound(our_client_id, proposal, published.assigned_sn),
          )
        #(core, published.state)
      }
    }
    let #(core, _, next) = root_set(core, "next", json.int(8))
    next.client_sequence_number |> expect.to_equal(reserved)
    let accepted =
      sequencing.assign_sequence_number(
        server,
        our_client_id,
        next.client_sequence_number,
        next.reference_sequence_number,
      )
      |> expect.to_be_ok
    let #(core, _) =
      apply(core, echo_outbound(our_client_id, next, accepted.assigned_sn))
    root_get(core, "next") |> expect.to_equal(Ok(json.int(8)))
  })
}

pub fn issue45_attach_discovers_nested_false_pending_handle_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let core =
    runtime_core.create_detached(core, "watershed/grand", channel.InitMap)
    |> expect.to_be_ok
  let marker =
    json.object([
      #("type", json.string(handle.fluid_handle_type)),
      #("url", json.string("grand")),
      #("payloadPending", json.bool(False)),
    ])
  let assert Ok(#(core, _, [])) =
    runtime_core.set(
      core,
      "watershed/child",
      "nested",
      json.array([json.object([#("reference", marker)])], fn(value) { value }),
    )
  let assert Ok(#(_, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "child",
      handle.encode_handle("watershed/child"),
    )
  let assert [
    DecodedAttach(grand, _),
    DecodedAttach(child, _),
    DecodedChannelOperation(root, channel.MapOperation(Set("child", value))),
  ] = list.map(outbound, decode_outbound_contents)
  #(grand, child, root)
  |> expect.to_equal(#("watershed/grand", "watershed/child", "watershed/root"))
  value |> expect.to_equal(handle.encode_handle("watershed/child"))
}

pub fn handle_set_emits_cycle_safe_attach_post_order_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/a", channel.InitMap)
    |> expect.to_be_ok
  let core =
    runtime_core.create_detached(core, "watershed/b", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(
      core,
      "watershed/a",
      "peer",
      handle.encode_handle("watershed/b"),
    )
  let assert Ok(#(core, _, [])) =
    runtime_core.set(
      core,
      "watershed/b",
      "peer",
      handle.encode_handle("watershed/a"),
    )

  let assert Ok(#(_, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "ref",
      handle.encode_handle("watershed/a"),
    )

  list.map(outbound, decode_outbound_contents)
  |> expect.to_equal([
    DecodedAttach(
      address: "watershed/b",
      snapshot: channel.MapSnapshot([
        #("peer", handle.encode_handle("watershed/a")),
      ]),
    ),
    DecodedAttach(
      address: "watershed/a",
      snapshot: channel.MapSnapshot([
        #("peer", handle.encode_handle("watershed/b")),
      ]),
    ),
    DecodedChannelOperation(
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "ref",
        handle.encode_handle("watershed/a"),
      )),
    ),
  ])
}

pub fn edits_between_attach_submit_and_ack_queue_fifo_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/child", "a", json.int(1))
  let assert Ok(#(core, _, initial_outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "ref",
      handle.encode_handle("watershed/child"),
    )
  list.length(initial_outbound) |> expect.to_equal(2)

  let assert Ok(#(core, events, [child_outbound])) =
    runtime_core.set(core, "watershed/child", "a", json.int(2))
  events
  |> expect.to_equal([
    #(
      "watershed/child",
      channel.MapEvent(ValueChanged(
        key: "a",
        previous_value: Some(json.int(1)),
        value: Some(json.int(2)),
        local: True,
      )),
    ),
  ])
  decode_outbound_contents(child_outbound)
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/child",
    operation: channel.MapOperation(Set("a", json.int(2))),
  ))
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightAttach(
      client_id: our_client_id,
      client_sequence_number: 1,
      address: "watershed/child",
      snapshot: channel.MapSnapshot([#("a", json.int(1))]),
    ),
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 2,
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "ref",
        handle.encode_handle("watershed/child"),
      )),
      meta: channel.NoMeta,
    ),
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 3,
      address: "watershed/child",
      operation: channel.MapOperation(Set("a", json.int(2))),
      meta: channel.NoMeta,
    ),
  ])

  let #(core, attach_events) =
    apply_tagged(
      core,
      attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/child",
        snapshot: [#("a", json.int(1))],
      ),
    )
  attach_events |> expect.to_equal([])

  let #(core, root_events_) =
    apply(
      core,
      map_operation_message(
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("ref", handle.encode_handle("watershed/child")),
      ),
    )
  root_events_ |> expect.to_equal([])

  let #(core, child_events) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/child",
        client_id: our_client_id,
        sequence_number: 4,
        client_sequence_number: 3,
        operation: Set("a", json.int(2)),
      ),
    )
  child_events |> expect.to_equal([])
  runtime_core.get(core, "watershed/child", "a")
  |> expect.to_equal(Ok(json.int(2)))
  core.in_flight |> expect.to_equal([])
}

pub fn attach_ack_pops_with_no_events_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/child", "a", json.int(1))
  let assert Ok(#(core, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "ref",
      handle.encode_handle("watershed/child"),
    )
  outbound
  |> expect.to_equal([
    expect.to_be_ok(wire_op.outbound_attach_operation(
      address: "watershed/child",
      client_sequence_number: 1,
      reference_sequence_number: 1,
      snapshot: channel.MapSnapshot([#("a", json.int(1))]),
    )),
    expect.to_be_ok(wire_op.outbound_channel_operation(
      address: "watershed/root",
      client_sequence_number: 2,
      reference_sequence_number: 1,
      operation: channel.MapOperation(Set(
        "ref",
        handle.encode_handle("watershed/child"),
      )),
    )),
  ])

  let #(core, events) =
    apply_tagged(
      core,
      attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/child",
        snapshot: [#("a", json.int(1))],
      ),
    )
  events |> expect.to_equal([])
  runtime_core.entries(core, "watershed/child")
  |> expect.to_equal([#("a", json.int(1))])
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 2,
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "ref",
        handle.encode_handle("watershed/child"),
      )),
      meta: channel.NoMeta,
    ),
  ])
}

pub fn attach_ack_mismatch_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/child", "a", json.int(1))
  let assert Ok(#(core, _, _)) =
    runtime_core.set(
      core,
      "watershed/root",
      "ref",
      handle.encode_handle("watershed/child"),
    )

  runtime_core.handle_sequenced(
    core,
    attach_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      address: "watershed/child",
      snapshot: [#("wrong", json.int(1))],
    ),
  )
  |> expect_error(is_ack_mismatch)
}

pub fn attach_ack_value_mismatch_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/child", "a", json.int(1))
  let assert Ok(#(core, _, _)) =
    runtime_core.set(
      core,
      "watershed/root",
      "ref",
      handle.encode_handle("watershed/child"),
    )

  runtime_core.handle_sequenced(
    core,
    attach_message(
      client_id: our_client_id,
      sequence_number: 2,
      client_sequence_number: 1,
      address: "watershed/child",
      snapshot: [#("a", json.int(2))],
    ),
  )
  |> expect_error(is_ack_mismatch)
}

pub fn reconnect_resubmit_preserves_interleaved_attach_and_operation_queue_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/child", "a", json.int(1))
  let assert Ok(#(core, _, _)) =
    runtime_core.set(
      core,
      "watershed/root",
      "ref",
      handle.encode_handle("watershed/child"),
    )
  let assert Ok(#(core, _, _)) =
    runtime_core.set(core, "watershed/child", "a", json.int(2))

  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 5),
    )
  let #(core, outbound) = expect.to_be_ok(runtime_core.resubmit(core))

  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightAttach(
      client_id: reconnect_client_id,
      client_sequence_number: 1,
      address: "watershed/child",
      snapshot: channel.MapSnapshot([#("a", json.int(1))]),
    ),
    runtime_core.InFlightOperation(
      client_id: reconnect_client_id,
      client_sequence_number: 2,
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "ref",
        handle.encode_handle("watershed/child"),
      )),
      meta: channel.NoMeta,
    ),
    runtime_core.InFlightOperation(
      client_id: reconnect_client_id,
      client_sequence_number: 3,
      address: "watershed/child",
      operation: channel.MapOperation(Set("a", json.int(2))),
      meta: channel.NoMeta,
    ),
  ])
  list.map(outbound, decode_outbound_contents)
  |> expect.to_equal([
    DecodedAttach(
      address: "watershed/child",
      snapshot: channel.MapSnapshot([#("a", json.int(1))]),
    ),
    DecodedChannelOperation(
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "ref",
        handle.encode_handle("watershed/child"),
      )),
    ),
    DecodedChannelOperation(
      address: "watershed/child",
      operation: channel.MapOperation(Set("a", json.int(2))),
    ),
  ])
}

pub fn bootstrap_from_multi_channel_summary_and_attach_replay_test() -> Nil {
  let summary =
    runtime_core.Summary(
      sequence_number: 5,
      channels: [
        #("watershed/root", channel.MapSnapshot([#("die", json.int(4))])),
        #("watershed/child", channel.MapSnapshot([#("a", json.int(1))])),
      ],
      members: [],
    )
  let deltas = [
    attach_message(
      client_id: other_client_id,
      sequence_number: 6,
      client_sequence_number: 1,
      address: "watershed/grand",
      snapshot: [#("g", json.int(9))],
    ),
    channel_operation_message(
      address: "watershed/child",
      client_id: other_client_id,
      sequence_number: 7,
      client_sequence_number: 2,
      operation: Set("b", json.int(2)),
    ),
  ]

  case
    runtime_core.bootstrap(connected_message(deltas, 8), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> {
      root_get(core, "die") |> expect.to_equal(Ok(json.int(4)))
      runtime_core.get(core, "watershed/child", "a")
      |> expect.to_equal(Ok(json.int(1)))
      runtime_core.get(core, "watershed/child", "b")
      |> expect.to_equal(Ok(json.int(2)))
      runtime_core.get(core, "watershed/grand", "g")
      |> expect.to_equal(Ok(json.int(9)))
      checked.value(runtime_core.summary_channels(core))
      |> expect.to_equal([
        #("watershed/root", channel.MapSnapshot([#("die", json.int(4))])),
        #(
          "watershed/child",
          channel.MapSnapshot([#("a", json.int(1)), #("b", json.int(2))]),
        ),
        #("watershed/grand", channel.MapSnapshot([#("g", json.int(9))])),
      ])
    }
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected multi-channel summary bootstrap to succeed"
  }
}

pub fn bootstrap_from_bare_attach_history_test() -> Nil {
  let history = [
    attach_message(
      client_id: other_client_id,
      sequence_number: 1,
      client_sequence_number: 1,
      address: "watershed/child",
      snapshot: [#("a", json.int(1))],
    ),
    channel_operation_message(
      address: "watershed/child",
      client_id: other_client_id,
      sequence_number: 2,
      client_sequence_number: 2,
      operation: Set("b", json.int(2)),
    ),
    map_operation_message(
      client_id: other_client_id,
      sequence_number: 3,
      client_sequence_number: 3,
      operation: Set("ref", handle.encode_handle("watershed/child")),
    ),
  ]

  case runtime_core.bootstrap(connected_message(history, 4), summary: None) {
    Ok(runtime_core.Complete(core)) -> {
      runtime_core.get(core, "watershed/child", "a")
      |> expect.to_equal(Ok(json.int(1)))
      runtime_core.get(core, "watershed/child", "b")
      |> expect.to_equal(Ok(json.int(2)))
      root_get(core, "ref")
      |> expect.to_equal(Ok(handle.encode_handle("watershed/child")))
      checked.value(runtime_core.summary_channels(core))
      |> expect.to_equal([
        #(
          "watershed/root",
          channel.MapSnapshot([
            #("ref", handle.encode_handle("watershed/child")),
          ]),
        ),
        #(
          "watershed/child",
          channel.MapSnapshot([#("a", json.int(1)), #("b", json.int(2))]),
        ),
      ])
    }
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected attach history bootstrap to succeed"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Counter channels (R2)
// ─────────────────────────────────────────────────────────────────────────────

fn counter_operation_message(
  address address: String,
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: counter_kernel.CounterOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_counter_envelope(address, operation)),
    ),
  )
}

fn counter_attach_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  value value: Int,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_attach(
        address,
        channel.CounterSnapshot(value),
      )),
    ),
  )
}

pub fn loaded_document_captures_sequenced_counter_attachment_test() -> Nil {
  let assert Ok(initial) =
    fluid_document.native(1, 0, [], [
      #("watershed/root", channel.MapSnapshot([])),
    ])
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(connected_message([], 1), initial)
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(
      core,
      counter_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/tally",
        value: 9,
      ),
    )
  let summary = case runtime_core.capture_summary(core) {
    Ok(summary) -> summary
    Error(error) ->
      panic as { "loaded attachment capture: " <> string.inspect(error) }
  }
  let assert Ok(encoded) = fluid_document.encode(summary)
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(restored) = fluid_document.decode(encoded, None, session, view)
  let assert Ok(runtime_core.Complete(reloaded)) =
    runtime_core.bootstrap_document(connected_message([], 2), restored)
  runtime_core.counter_value(reloaded, "watershed/tally")
  |> expect.to_equal(Ok(9))
}

pub fn loaded_document_captures_sequenced_alias_test() -> Nil {
  let assert Ok(initial) =
    fluid_document.native(1, 0, [], [
      #("watershed/root", channel.MapSnapshot([])),
    ])
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(connected_message([], 1), initial)
  let alias =
    fluid_container.DecodedBatch(False, None, [
      fluid_container.ContainerMessage(
        fluid_container.DatastoreAlias("watershed", "second"),
        0,
        None,
      ),
    ])
  let assert Ok(contents) = fluid_container.encode_batch(alias)
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(
      core,
      sequenced_message(
        client_id: Some(other_client_id),
        sequence_number: 2,
        client_sequence_number: 1,
        message_type: "op",
        contents: json_to_dynamic(contents),
      ),
    )
  let assert Ok(summary) = runtime_core.capture_summary(core)
  fluid_document.aliases(summary)
  |> expect.to_equal([#("root", "watershed"), #("second", "watershed")])
  let assert Ok(encoded) = fluid_document.encode(summary)
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(restored) = fluid_document.decode(encoded, None, session, view)
  fluid_document.aliases(restored)
  |> expect.to_equal(fluid_document.aliases(summary))
}

pub fn loaded_document_captures_sequenced_datastore_test() -> Nil {
  let assert Ok(initial) =
    fluid_document.native(1, 0, [], [
      #("watershed/root", channel.MapSnapshot([])),
    ])
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(connected_message([], 1), initial)
  let component =
    json.object([
      #("pkg", json.string("[\"other\"]")),
      #("summaryFormatVersion", json.int(2)),
      #("isRootDataStore", json.bool(False)),
    ])
  let contents =
    json.object([
      #("id", json.string("other-store")),
      #("type", json.string("other")),
      #(
        "snapshot",
        json.object([
          #(
            "entries",
            json.array(
              [
                json.object([
                  #("path", json.string(".component")),
                  #("mode", json.string("100644")),
                  #("type", json.string("Blob")),
                  #(
                    "value",
                    json.object([
                      #("contents", json.string(json.to_string(component))),
                      #("encoding", json.string("utf-8")),
                    ]),
                  ),
                ]),
                json.object([
                  #("path", json.string(".channels")),
                  #("mode", json.string("040000")),
                  #("type", json.string("Tree")),
                  #(
                    "value",
                    json.object([#("entries", json.array([], fn(x) { x }))]),
                  ),
                ]),
              ],
              fn(value) { value },
            ),
          ),
        ]),
      ),
    ])
  let batch =
    fluid_container.DecodedBatch(False, None, [
      fluid_container.ContainerMessage(
        fluid_container.DatastoreAttach("other-store", contents),
        0,
        None,
      ),
    ])
  let assert Ok(encoded) = fluid_container.encode_batch(batch)
  let core = case
    runtime_core.handle_sequenced(
      core,
      sequenced_message(
        client_id: Some(other_client_id),
        sequence_number: 2,
        client_sequence_number: 1,
        message_type: "op",
        contents: json_to_dynamic(encoded),
      ),
    )
  {
    Ok(#(core, _)) -> core
    Error(error) ->
      panic as { "datastore attach rejected: " <> string.inspect(error) }
  }
  let summary = case runtime_core.capture_summary(core) {
    Ok(summary) -> summary
    Error(error) ->
      panic as { "datastore capture rejected: " <> string.inspect(error) }
  }
  let assert Ok(encoded) = fluid_document.encode(summary)
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let restored = case fluid_document.decode(encoded, None, session, view) {
    Ok(restored) -> restored
    Error(error) ->
      panic as { "datastore reload rejected: " <> string.inspect(error) }
  }
  let assert Ok(store) =
    list.find(fluid_document.datastores(restored), fn(store) {
      store.id == "other-store"
    })
  store.package_path |> expect.to_equal(["other"])
}

pub fn loaded_document_rejects_duplicate_explicit_batch_before_map_apply_test() -> Nil {
  let assert Ok(initial) =
    fluid_document.native(2, 0, [], [
      #("watershed/root", channel.MapSnapshot([#("x", json.int(1))])),
    ])
  let old =
    map_operation_message(
      client_id: "old-client",
      sequence_number: 3,
      client_sequence_number: 1,
      operation: Set("x", json.int(1)),
    )
  let assert Ok(initial) = fluid_document.advance(initial, old)
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(connected_message([], 3), initial)
  let assert Ok(#(core, _)) =
    runtime_core.handle_sequenced(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 7,
        operation: Set("x", json.int(2)),
      ),
    )
  let duplicate =
    types.SequencedDocumentMessage(
      ..map_operation_message(
        client_id: "resubmitted-client",
        sequence_number: 5,
        client_sequence_number: 2,
        operation: Set("x", json.int(1)),
      ),
      metadata: Some(
        json_to_dynamic(
          json.object([#("batchId", json.string("old-client_[1]"))]),
        ),
      ),
    )
  case runtime_core.handle_sequenced(core, duplicate) {
    Error(_) -> Nil
    Ok(#(applied, _)) ->
      runtime_core.get(applied, "watershed/root", "x")
      |> expect.to_equal(Ok(json.int(2)))
  }
  runtime_core.get(core, "watershed/root", "x")
  |> expect.to_equal(Ok(json.int(2)))
  core.last_seen_sequence_number |> expect.to_equal(4)
  let assert Ok(summary) = runtime_core.capture_summary(core)
  let assert Ok(encoded) = fluid_document.encode(summary)
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(reloaded) = fluid_document.decode(encoded, None, session, view)
  let assert Ok(runtime_core.Complete(reloaded)) =
    runtime_core.bootstrap_document(connected_message([], 4), reloaded)
  runtime_core.get(reloaded, "watershed/root", "x")
  |> expect.to_equal(Ok(json.int(2)))
}

pub fn loaded_document_tracks_explicit_batch_id_until_window_passes_test() -> Nil {
  let assert Ok(initial) =
    fluid_document.native(2, 0, [], [
      #("watershed/root", channel.MapSnapshot([#("x", json.int(0))])),
    ])
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(connected_message([], 2), initial)
  let first =
    types.SequencedDocumentMessage(
      ..map_operation_message(
        client_id: "first-session",
        sequence_number: 3,
        client_sequence_number: 1,
        operation: Set("x", json.int(1)),
      ),
      metadata: Some(
        json_to_dynamic(
          json.object([#("batchId", json.string("original-session_[6]"))]),
        ),
      ),
    )
  let assert Ok(#(core, _)) = runtime_core.handle_sequenced(core, first)
  let retry =
    types.SequencedDocumentMessage(
      ..map_operation_message(
        client_id: "second-session",
        sequence_number: 4,
        client_sequence_number: 1,
        operation: Set("x", json.int(99)),
      ),
      metadata: Some(
        json_to_dynamic(
          json.object([#("batchId", json.string("original-session_[6]"))]),
        ),
      ),
    )
  let assert Error(_) = runtime_core.handle_sequenced(core, retry)
  runtime_core.get(core, "watershed/root", "x")
  |> expect.to_equal(Ok(json.int(1)))
  let expired =
    types.SequencedDocumentMessage(..retry, minimum_sequence_number: 4)
  let assert Ok(#(core, _)) = runtime_core.handle_sequenced(core, expired)
  runtime_core.get(core, "watershed/root", "x")
  |> expect.to_equal(Ok(json.int(99)))
  let assert Ok(summary) = runtime_core.capture_summary(core)
  let assert Ok(_) = fluid_document.encode(summary)
  Nil
}

pub fn detached_counter_increment_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/tally", channel.InitCounter)
    |> expect.to_be_ok

  let assert Ok(#(core, events, outbound)) =
    runtime_core.increment(core, "watershed/tally", 3)
  events
  |> expect.to_equal([
    #("watershed/tally", channel.CounterEvent(counter_kernel.Incremented(3, 3))),
  ])
  outbound |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(3))
}

pub fn counter_attach_via_handle_then_operations_round_trip_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/tally", channel.InitCounter)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.increment(core, "watershed/tally", 2)

  // Storing the handle attaches the counter with its optimistic value.
  let assert Ok(#(core, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "tally",
      handle.encode_handle("watershed/tally"),
    )
  list.map(outbound, decode_outbound_contents)
  |> expect.to_equal([
    DecodedAttach(
      address: "watershed/tally",
      snapshot: channel.CounterSnapshot(2),
    ),
    DecodedChannelOperation(
      address: "watershed/root",
      operation: channel.MapOperation(Set(
        "tally",
        handle.encode_handle("watershed/tally"),
      )),
    ),
  ])

  // Server echoes both; the acks retire them silently.
  let #(core, events) =
    apply_tagged(
      core,
      counter_attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/tally",
        value: 2,
      ),
    )
  events |> expect.to_equal([])
  let #(core, _) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/root",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("tally", handle.encode_handle("watershed/tally")),
      ),
    )
  core.in_flight |> expect.to_equal([])

  // An attached increment goes on the wire with the next CSN.
  let assert Ok(#(core, events, [outbound_operation])) =
    runtime_core.increment(core, "watershed/tally", 5)
  events
  |> expect.to_equal([
    #("watershed/tally", channel.CounterEvent(counter_kernel.Incremented(5, 7))),
  ])
  outbound_operation.client_sequence_number |> expect.to_equal(3)
  decode_outbound_contents(outbound_operation)
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/tally",
    operation: channel.CounterOperation(counter_kernel.Increment(5)),
  ))

  // A remote increment applies on top of the optimistic value.
  let #(core, events) =
    apply_tagged(
      core,
      counter_operation_message(
        address: "watershed/tally",
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 1,
        operation: counter_kernel.Increment(10),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/tally",
      channel.CounterEvent(counter_kernel.Incremented(10, 17)),
    ),
  ])

  // Our own echo retires the pending increment without events.
  let #(core, events) =
    apply_tagged(
      core,
      counter_operation_message(
        address: "watershed/tally",
        client_id: our_client_id,
        sequence_number: 5,
        client_sequence_number: 3,
        operation: counter_kernel.Increment(5),
      ),
    )
  events |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(17))
}

pub fn remote_counter_attach_then_wrong_amount_ack_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, events) =
    apply_tagged(
      core,
      counter_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/tally",
        value: 40,
      ),
    )
  events |> expect.to_equal([])
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(40))

  let assert Ok(#(core, _, [_])) =
    runtime_core.increment(core, "watershed/tally", 1)
  expect_error(
    runtime_core.handle_sequenced(
      core,
      counter_operation_message(
        address: "watershed/tally",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 1,
        operation: counter_kernel.Increment(9),
      ),
    ),
    is_ack_mismatch,
  )
}

pub fn reconnect_resubmits_counter_operations_restamped_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      counter_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/tally",
        value: 0,
      ),
    )
  let assert Ok(#(core, _, [_])) =
    runtime_core.increment(core, "watershed/tally", 1)
  let assert Ok(#(core, _, [_])) =
    runtime_core.increment(core, "watershed/tally", 2)

  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 2),
    )
  let #(core, outbound) = expect.to_be_ok(runtime_core.resubmit(core))

  list.map(outbound, fn(operation) { operation.client_sequence_number })
  |> expect.to_equal([1, 2])
  list.map(outbound, fn(operation) { operation.metadata })
  |> expect.to_equal([
    Some(json.object([#("batchId", json.string("default_dice_2_[1]"))])),
    Some(json.object([#("batchId", json.string("default_dice_2_[2]"))])),
  ])
  list.map(outbound, decode_outbound_contents)
  |> expect.to_equal([
    DecodedChannelOperation(
      address: "watershed/tally",
      operation: channel.CounterOperation(counter_kernel.Increment(1)),
    ),
    DecodedChannelOperation(
      address: "watershed/tally",
      operation: channel.CounterOperation(counter_kernel.Increment(2)),
    ),
  ])
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(3))

  // The restamped echoes ack cleanly under the new client id.
  let assert [first, second] = outbound
  let #(core, _) =
    apply_tagged(core, echo_outbound(reconnect_client_id, first, 3))
  let #(core, _) =
    apply_tagged(core, echo_outbound(reconnect_client_id, second, 4))
  core.in_flight |> expect.to_equal([])
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(3))
}

// ─────────────────────────────────────────────────────────────────────────────
// Claims channels (R3)
// ─────────────────────────────────────────────────────────────────────────────

fn claim_operation_message(
  address address: String,
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: claims_kernel.ClaimOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_claim_envelope(address, operation)),
    ),
  )
}

fn claim_attach_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  entries entries: List(#(String, Json, Int)),
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_attach(
        address,
        channel.ClaimsSnapshot(entries),
      )),
    ),
  )
}

pub fn reconnect_resubmits_pending_claim_and_surfaces_resolution_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      claim_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/locks",
        entries: [],
      ),
    )

  let assert Ok(runtime_core.ClaimPending(
    core: core,
    outbound: [first],
    immediate_outcome: None,
  )) =
    runtime_core.claim_once(
      core,
      "watershed/locks",
      "owner",
      json.string("alice"),
    )
  decode_outbound_contents(first)
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/locks",
    operation: channel.ClaimsOperation(claims_kernel.Claim(
      key: "owner",
      value: json.string("alice"),
      reference_sequence_number: 2,
    )),
  ))

  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 3),
    )
  let #(core, _) =
    apply(core, join_message(sequence_number: 3, joining: reconnect_client_id))
  let #(core, outbound) = expect.to_be_ok(runtime_core.resubmit(core))
  let assert [resubmitted] = outbound
  resubmitted.client_sequence_number |> expect.to_equal(1)
  resubmitted.reference_sequence_number |> expect.to_equal(3)
  decode_outbound_contents(resubmitted)
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/locks",
    operation: channel.ClaimsOperation(claims_kernel.Claim(
      key: "owner",
      value: json.string("alice"),
      reference_sequence_number: 2,
    )),
  ))

  let ack = echo_outbound(reconnect_client_id, resubmitted, 4)
  let assert Ok(#(core, ingested)) =
    runtime_core.handle_sequenced(core, with_pending_rsn(core, ack))
  ingested.events
  |> expect.to_equal([
    #(
      "watershed/locks",
      channel.ClaimsEvent(claims_kernel.Claimed("owner", True)),
    ),
  ])
  ingested.resolutions
  |> expect.to_equal([
    #(
      "watershed/locks",
      channel.ClaimResolved(
        "owner",
        claims_kernel.Accepted(json.string("alice")),
      ),
    ),
  ])
  runtime_core.get_claim(core, "watershed/locks", "owner")
  |> expect.to_equal(Ok(json.string("alice")))
  core.in_flight |> expect.to_equal([])
}

pub fn claims_summary_round_trip_preserves_sequence_numbers_test() -> Nil {
  let summary =
    runtime_core.Summary(
      sequence_number: 5,
      channels: [
        #("watershed/root", channel.MapSnapshot([])),
        #(
          "watershed/locks",
          channel.ClaimsSnapshot([#("owner", json.string("alice"), 5)]),
        ),
      ],
      members: [],
    )
  let core = case
    runtime_core.bootstrap(connected_message([], 5), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to complete"
  }
  checked.value(runtime_core.summary_channels(core))
  |> expect.to_equal([
    #("watershed/root", channel.MapSnapshot([])),
    #(
      "watershed/locks",
      channel.ClaimsSnapshot([#("owner", json.string("alice"), 5)]),
    ),
  ])

  let #(core, stale_events) =
    apply_tagged(
      core,
      claim_operation_message(
        address: "watershed/locks",
        client_id: other_client_id,
        sequence_number: 6,
        client_sequence_number: 1,
        operation: claims_kernel.Claim("owner", json.string("stale"), 0),
      ),
    )
  stale_events |> expect.to_equal([])
  runtime_core.get_claim(core, "watershed/locks", "owner")
  |> expect.to_equal(Ok(json.string("alice")))

  let #(core, events) =
    apply_tagged(
      core,
      claim_operation_message(
        address: "watershed/locks",
        client_id: other_client_id,
        sequence_number: 7,
        client_sequence_number: 2,
        operation: claims_kernel.Claim("owner", json.string("carol"), 5),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/locks",
      channel.ClaimsEvent(claims_kernel.Claimed("owner", False)),
    ),
  ])
  runtime_core.get_claim(core, "watershed/locks", "owner")
  |> expect.to_equal(Ok(json.string("carol")))
  checked.value(runtime_core.summary_channels(core))
  |> expect.to_equal([
    #("watershed/root", channel.MapSnapshot([])),
    #(
      "watershed/locks",
      channel.ClaimsSnapshot([#("owner", json.string("carol"), 7)]),
    ),
  ])
}

// ─────────────────────────────────────────────────────────────────────────────
// OR-map channels (OM4)
// ─────────────────────────────────────────────────────────────────────────────

fn or_map_operation_message(
  address address: String,
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: or_map_kernel.OrMapOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_or_map_envelope(address, operation)),
    ),
  )
}

fn or_map_attach_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  snapshot snapshot: channel.Snapshot,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_attach(address, snapshot)),
    ),
  )
}

fn remote_tally_operation(
  key: String,
  amount: Int,
) -> or_map_kernel.OrMapOperation {
  let state =
    or_map_kernel.new(replica_id.new(other_client_id), or_map_kernel.TallyMode)
  let assert Ok(#(_, _, operation, _)) =
    or_map_kernel.increment(state, key, amount)
  operation
}

fn or_map_snapshot_entries(
  snapshot: channel.Snapshot,
) -> List(#(String, or_map_kernel.OrMapValue)) {
  let assert channel.OrMapSnapshot(mode, raw_state) = snapshot
  let assert Ok(kernel) =
    or_map_kernel.from_sequenced(raw_state, mode, replica_id.new("test-loader"))
  or_map_kernel.entries(kernel)
}

pub fn detached_or_map_increment_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(
      core,
      "watershed/scores",
      channel.InitOrMap(or_map_kernel.TallyMode),
    )
    |> expect.to_be_ok

  let assert Ok(#(core, events, outbound)) =
    runtime_core.or_map_increment(core, "watershed/scores", "score", 3)
  events
  |> expect.to_equal([
    #(
      "watershed/scores",
      channel.OrMapEvent(or_map_kernel.TallyUpdated("score", 3, 3)),
    ),
  ])
  outbound |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.or_map_value(core, "watershed/scores", "score")
  |> expect.to_equal(Ok(or_map_kernel.Tally(3)))
}

pub fn or_map_set_detached_promotion_and_member_ack_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(
      core,
      "watershed/sets",
      channel.InitOrMap(or_map_kernel.OrSetMode),
    )
    |> expect.to_be_ok
  let assert Ok(#(core, [], [])) =
    runtime_core.or_map_remove_member(
      core,
      "watershed/sets",
      "missing",
      "draft",
    )
  runtime_core.or_map_value(core, "watershed/sets", "missing")
  |> expect.to_equal(Error(Nil))
  let assert Ok(#(core, events, [])) =
    runtime_core.or_map_add_member(core, "watershed/sets", "doc", "draft")
  events
  |> expect.to_equal([
    #(
      "watershed/sets",
      channel.OrMapEvent(or_map_kernel.SetMembersUpdated("doc", ["draft"])),
    ),
  ])
  let assert Ok(#(core, _, [attach, _])) =
    runtime_core.set(
      core,
      "watershed/root",
      "sets",
      handle.encode_handle("watershed/sets"),
    )
  let assert DecodedAttach("watershed/sets", snapshot) =
    decode_outbound_contents(attach)
  or_map_snapshot_entries(snapshot)
  |> expect.to_equal([#("doc", or_map_kernel.SetMembers(["draft"]))])
  let #(core, _) =
    apply_tagged(
      core,
      or_map_attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/sets",
        snapshot: snapshot,
      ),
    )
  let #(core, _) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/root",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("sets", handle.encode_handle("watershed/sets")),
      ),
    )
  let assert Ok(#(core, [], [duplicate])) =
    runtime_core.or_map_add_member(core, "watershed/sets", "doc", "draft")
  duplicate.client_sequence_number |> expect.to_equal(3)
  let assert DecodedChannelOperation(
    "watershed/sets",
    channel.OrMapOperation(operation),
  ) = decode_outbound_contents(duplicate)
  let assert #(core, []) =
    apply_tagged(
      core,
      with_pending_rsn(
        core,
        or_map_operation_message(
          address: "watershed/sets",
          client_id: our_client_id,
          sequence_number: 4,
          client_sequence_number: 3,
          operation: operation,
        ),
      ),
    )
  core.in_flight |> expect.to_equal([])
  let assert Ok(#(core, events, [remove])) =
    runtime_core.or_map_remove_member(core, "watershed/sets", "doc", "draft")
  events
  |> expect.to_equal([
    #(
      "watershed/sets",
      channel.OrMapEvent(or_map_kernel.SetMembersUpdated("doc", [])),
    ),
  ])
  let assert DecodedChannelOperation(
    "watershed/sets",
    channel.OrMapOperation(operation),
  ) = decode_outbound_contents(remove)
  let assert #(core, []) =
    apply_tagged(
      core,
      or_map_operation_message(
        address: "watershed/sets",
        client_id: our_client_id,
        sequence_number: 5,
        client_sequence_number: 4,
        operation: operation,
      ),
    )
  core.in_flight |> expect.to_equal([])
  runtime_core.or_map_value(core, "watershed/sets", "doc")
  |> expect.to_equal(Ok(or_map_kernel.SetMembers([])))
}

pub fn or_map_member_edits_keep_wrong_mode_and_wrong_channel_errors_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(
      core,
      "watershed/tally",
      channel.InitOrMap(or_map_kernel.TallyMode),
    )
    |> expect.to_be_ok
  let assert Error(runtime_core.OrMapModeMismatch(
    address: "watershed/tally",
    ..,
  )) = runtime_core.or_map_add_member(core, "watershed/tally", "doc", "draft")
  let assert Error(runtime_core.OrMapModeMismatch(
    address: "watershed/tally",
    ..,
  )) =
    runtime_core.or_map_remove_member(core, "watershed/tally", "doc", "draft")
  let assert Error(runtime_core.WrongChannelType(
    address: "watershed/root",
    expected: channel.OrMapChannel,
    actual: channel.MapChannel,
  )) = runtime_core.or_map_add_member(core, "watershed/root", "doc", "draft")
  let assert Error(runtime_core.WrongChannelType(
    address: "watershed/root",
    expected: channel.OrMapChannel,
    actual: channel.MapChannel,
  )) = runtime_core.or_map_remove_member(core, "watershed/root", "doc", "draft")
  Nil
}

pub fn or_map_member_clock_exhaustion_has_address_in_attached_and_detached_core_test() -> Nil {
  let empty =
    or_map_kernel.new(replica_id.new(our_client_id), or_map_kernel.OrSetMode)
  let raw = or_map.to_json(or_map_kernel.sequenced(empty)) |> json.to_string
  let exhausted =
    string.replace(raw, "\"clock\":0", "\"clock\":9007199254740991")
  exhausted |> expect.to_not_equal(raw)
  let assert Ok(kernel) =
    or_map_kernel.from_summary(exhausted, replica_id.new(our_client_id))
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let detached =
    runtime_core.Core(
      ..core,
      detached: dict.insert(
        core.detached,
        "watershed/sets",
        channel.OrMapState(kernel),
      ),
    )
  let attached =
    runtime_core.Core(
      ..core,
      channels: dict.insert(
        core.channels,
        "watershed/sets",
        channel.OrMapState(kernel),
      ),
    )
  list.each([detached, attached], fn(core) {
    let assert Error(runtime_core.OrMapOperationFailed(
      address: "watershed/sets",
      detail: detail,
    )) = runtime_core.or_map_add_member(core, "watershed/sets", "doc", "draft")
    string.is_empty(detail) |> expect.to_be_false
  })
}

pub fn or_map_attach_via_handle_then_operations_round_trip_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(
      core,
      "watershed/scores",
      channel.InitOrMap(or_map_kernel.TallyMode),
    )
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.or_map_increment(core, "watershed/scores", "score", 2)

  let assert Ok(#(core, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "scores",
      handle.encode_handle("watershed/scores"),
    )
  let assert [attach_outbound, root_outbound] =
    list.map(outbound, decode_outbound_contents)
  let assert DecodedAttach(
    address: "watershed/scores",
    snapshot: attach_snapshot,
  ) = attach_outbound
  or_map_snapshot_entries(attach_snapshot)
  |> expect.to_equal([#("score", or_map_kernel.Tally(2))])
  root_outbound
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/root",
    operation: channel.MapOperation(Set(
      "scores",
      handle.encode_handle("watershed/scores"),
    )),
  ))

  let #(core, events) =
    apply_tagged(
      core,
      or_map_attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/scores",
        snapshot: attach_snapshot,
      ),
    )
  events |> expect.to_equal([])
  let #(core, _) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/root",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("scores", handle.encode_handle("watershed/scores")),
      ),
    )
  core.in_flight |> expect.to_equal([])

  let assert Ok(#(core, events, [outbound_operation])) =
    runtime_core.or_map_increment(core, "watershed/scores", "score", 5)
  events
  |> expect.to_equal([
    #(
      "watershed/scores",
      channel.OrMapEvent(or_map_kernel.TallyUpdated("score", 5, 7)),
    ),
  ])
  outbound_operation.client_sequence_number |> expect.to_equal(3)
  let assert DecodedChannelOperation(
    address: "watershed/scores",
    operation: channel.OrMapOperation(own_operation),
  ) = decode_outbound_contents(outbound_operation)

  let #(core, events) =
    apply_tagged(
      core,
      or_map_operation_message(
        address: "watershed/scores",
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 1,
        operation: remote_tally_operation("score", 10),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/scores",
      channel.OrMapEvent(or_map_kernel.TallyUpdated("score", 10, 17)),
    ),
  ])

  let #(core, events) =
    apply_tagged(
      core,
      or_map_operation_message(
        address: "watershed/scores",
        client_id: our_client_id,
        sequence_number: 5,
        client_sequence_number: 3,
        operation: own_operation,
      ),
    )
  events |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.or_map_value(core, "watershed/scores", "score")
  |> expect.to_equal(Ok(or_map_kernel.Tally(17)))
}

pub fn or_map_mode_mismatch_edits_are_rejected_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(
      core,
      "watershed/registers",
      channel.InitOrMap(or_map_kernel.RegisterMode),
    )
    |> expect.to_be_ok
  case runtime_core.or_map_increment(core, "watershed/registers", "k", 1) {
    Error(runtime_core.OrMapModeMismatch(address: "watershed/registers", ..)) ->
      Nil
    Ok(_)
    | Error(runtime_core.AckMismatch(_))
    | Error(runtime_core.InboundFailed(..))
    | Error(runtime_core.BadOperationContents(_))
    | Error(runtime_core.HistoryGap(_))
    | Error(runtime_core.UnsupportedJsonOtHistory(..))
    | Error(runtime_core.UnsupportedJsonOtSubmission(..))
    | Error(runtime_core.UnknownChannel(..))
    | Error(runtime_core.DuplicateAttach(..))
    | Error(runtime_core.WrongChannelType(..))
    | Error(runtime_core.OrMapModeMismatch(..))
    | Error(runtime_core.OrMapOperationFailed(..))
    | Error(runtime_core.TaskNotAssigned(..))
    | Error(runtime_core.DirectoryOperationFailed(..))
    | Error(runtime_core.SequenceCrdtOperationFailed(..))
    | Error(runtime_core.GCounterOperationFailed(..))
    | Error(runtime_core.TextCrdtOperationFailed(..))
    | Error(runtime_core.LwwRegisterOperationFailed(..))
    | Error(runtime_core.LwwMapOperationFailed(..))
    | Error(runtime_core.BadSummaryChannel(..))
    | Error(runtime_core.BadBootstrapSeed(..))
    | Error(runtime_core.ChannelBoundaryFailed(..))
    | Error(runtime_core.ContainerOperationFailed(..))
    | Error(runtime_core.TreeOperationFailed(..))
    | Error(runtime_core.EmptyTreeEditBatch) ->
      panic as "expected increment on RegisterMode to be rejected"
  }

  let core =
    runtime_core.create_detached(
      core,
      "watershed/scores",
      channel.InitOrMap(or_map_kernel.TallyMode),
    )
    |> expect.to_be_ok
  case runtime_core.or_map_set(core, "watershed/scores", "k", "v", 10) {
    Error(runtime_core.OrMapModeMismatch(address: "watershed/scores", ..)) ->
      Nil
    Ok(_)
    | Error(runtime_core.AckMismatch(_))
    | Error(runtime_core.InboundFailed(..))
    | Error(runtime_core.BadOperationContents(_))
    | Error(runtime_core.HistoryGap(_))
    | Error(runtime_core.UnsupportedJsonOtHistory(..))
    | Error(runtime_core.UnsupportedJsonOtSubmission(..))
    | Error(runtime_core.UnknownChannel(..))
    | Error(runtime_core.DuplicateAttach(..))
    | Error(runtime_core.WrongChannelType(..))
    | Error(runtime_core.OrMapModeMismatch(..))
    | Error(runtime_core.OrMapOperationFailed(..))
    | Error(runtime_core.TaskNotAssigned(..))
    | Error(runtime_core.DirectoryOperationFailed(..))
    | Error(runtime_core.SequenceCrdtOperationFailed(..))
    | Error(runtime_core.GCounterOperationFailed(..))
    | Error(runtime_core.TextCrdtOperationFailed(..))
    | Error(runtime_core.LwwRegisterOperationFailed(..))
    | Error(runtime_core.LwwMapOperationFailed(..))
    | Error(runtime_core.BadSummaryChannel(..))
    | Error(runtime_core.BadBootstrapSeed(..))
    | Error(runtime_core.ChannelBoundaryFailed(..))
    | Error(runtime_core.ContainerOperationFailed(..))
    | Error(runtime_core.TreeOperationFailed(..))
    | Error(runtime_core.EmptyTreeEditBatch) ->
      panic as "expected set on TallyMode to be rejected"
  }
}

fn ack_mv_or_map_outbound(
  core: Core,
  outbound: wire.OutboundOperation,
) -> Core {
  let #(core, events) =
    apply_tagged(
      core,
      echo_outbound(
        core.client_id,
        outbound,
        core.last_seen_sequence_number + 1,
      ),
    )
  events |> expect.to_equal([])
  core
}

pub fn mv_or_map_runtime_submit_ack_resubmit_and_summary_test() -> Nil {
  let core =
    bootstrap([], 1)
    |> runtime_core.create_detached(
      "watershed/revisions",
      channel.InitOrMap(or_map_kernel.MvRegisterMode),
    )
    |> expect.to_be_ok
  let assert Ok(#(core, events, [])) =
    runtime_core.or_map_set_mv_register(
      core,
      "watershed/revisions",
      "gate",
      "initial",
    )
  events
  |> expect.to_equal([
    #(
      "watershed/revisions",
      channel.OrMapEvent(or_map_kernel.MvRegisterUpdated("gate", ["initial"])),
    ),
  ])
  let assert Ok(#(core, _, [attach, reference])) =
    runtime_core.set(
      core,
      "watershed/root",
      "revisions",
      handle.encode_handle("watershed/revisions"),
    )
  let core =
    core |> ack_mv_or_map_outbound(attach) |> ack_mv_or_map_outbound(reference)
  let assert Ok(#(core, _, [outbound])) =
    runtime_core.or_map_set_mv_register(
      core,
      "watershed/revisions",
      "gate",
      "local",
    )
  let assert Ok(#(_, _, remote)) =
    or_map_kernel.p2p_set_mv_register(
      or_map_kernel.new(replica_id.new("remote"), or_map_kernel.MvRegisterMode),
      "gate",
      "remote",
    )
  let #(core, events) =
    apply_tagged(
      core,
      or_map_operation_message(
        "watershed/revisions",
        other_client_id,
        4,
        1,
        remote,
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/revisions",
      channel.OrMapEvent(
        or_map_kernel.MvRegisterUpdated("gate", ["local", "remote"]),
      ),
    ),
  ])
  let assert Ok(#(core, [resubmitted])) =
    core
    |> runtime_core.adopt_reconnect(reconnect_connected("new-client", 4))
    |> expect.to_be_ok
    |> runtime_core.resubmit
  json.to_string(resubmitted.contents)
  |> expect.to_equal(json.to_string(outbound.contents))
  let core = ack_mv_or_map_outbound(core, resubmitted)
  runtime_core.or_map_values(core, "watershed/revisions", "gate")
  |> expect.to_equal(Ok(["local", "remote"]))
  let assert Ok(document) =
    fluid_document.native(
      core.last_seen_sequence_number,
      core.minimum_sequence_number,
      runtime_core.summary_members(core),
      checked.value(runtime_core.summary_channels(core)),
    )
  let assert Ok(hierarchy) = fluid_document.encode(document)
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(restored) =
    fluid_document.decode(hierarchy, None, session, view)
  let assert Ok(runtime_core.Complete(loaded)) =
    runtime_core.bootstrap_document(
      connected_message([], core.last_seen_sequence_number),
      restored,
    )
  runtime_core.or_map_values(loaded, "watershed/revisions", "gate")
  |> expect.to_equal(Ok(["local", "remote"]))
  let assert Ok(#(loaded, _, [resolution])) =
    runtime_core.or_map_set_mv_register(
      loaded,
      "watershed/revisions",
      "gate",
      "resolved",
    )
  let loaded = ack_mv_or_map_outbound(loaded, resolution)
  runtime_core.or_map_values(loaded, "watershed/revisions", "gate")
  |> expect.to_equal(Ok(["resolved"]))
}

pub fn mv_or_map_runtime_typed_reads_and_mode_errors_test() -> Nil {
  let core =
    bootstrap([], 1)
    |> runtime_core.create_detached(
      "watershed/tally",
      channel.InitOrMap(or_map_kernel.TallyMode),
    )
    |> expect.to_be_ok
    |> runtime_core.create_detached(
      "watershed/mv",
      channel.InitOrMap(or_map_kernel.MvRegisterMode),
    )
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.or_map_increment(core, "watershed/tally", "k", 1)
  runtime_core.or_map_values(core, "watershed/tally", "k")
  |> expect.to_equal(Error(Nil))
  runtime_core.or_map_values(core, "watershed/mv", "missing")
  |> expect.to_equal(Error(Nil))
  let assert Error(runtime_core.OrMapModeMismatch("watershed/tally", _)) =
    runtime_core.or_map_set_mv_register(core, "watershed/tally", "k", "wrong")
  let assert Error(runtime_core.OrMapModeMismatch("watershed/mv", _)) =
    runtime_core.or_map_set(core, "watershed/mv", "k", "wrong", 0)
  let assert Error(runtime_core.OrMapModeMismatch("watershed/mv", _)) =
    runtime_core.or_map_increment(core, "watershed/mv", "k", 1)
  let assert Error(runtime_core.UnknownChannel(..)) =
    runtime_core.or_map_set_mv_register(core, "watershed/absent", "k", "wrong")
  Nil
}

pub fn or_map_register_set_attaches_handle_dependencies_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      or_map_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/registers",
        snapshot: checked.value(
          channel.attach_snapshot(channel.new(
            channel.InitOrMap(or_map_kernel.RegisterMode),
            replica: other_client_id,
          )),
        ),
      ),
    )
  let core =
    runtime_core.create_detached(core, "watershed/child", channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.set(core, "watershed/child", "k", json.int(1))

  let encoded_handle = json.to_string(handle.encode_handle("watershed/child"))
  let assert Ok(#(_core, _events, outbound)) =
    runtime_core.or_map_set(
      core,
      "watershed/registers",
      "child",
      encoded_handle,
      99,
    )
  let assert [attach, operation] = list.map(outbound, decode_outbound_contents)
  attach
  |> expect.to_equal(DecodedAttach(
    address: "watershed/child",
    snapshot: channel.MapSnapshot([#("k", json.int(1))]),
  ))
  let assert DecodedChannelOperation(
    address: "watershed/registers",
    operation: channel.OrMapOperation(or_map_operation),
  ) = operation
  case or_map_operation {
    or_map_kernel.SetRegister("child", value, 99, _) ->
      value |> expect.to_equal(encoded_handle)
    or_map_kernel.SetRegister(..)
    | or_map_kernel.SetMvRegister(..)
    | or_map_kernel.Increment(..)
    | or_map_kernel.Remove(..) -> panic as "expected register set op"
    or_map_kernel.AddMember(..) | or_map_kernel.RemoveMember(..) ->
      panic as "expected register set op"
  }
}

pub fn wrong_channel_type_edits_are_rejected_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/tally", channel.InitCounter)
    |> expect.to_be_ok

  // Map verbs on a counter channel are rejected, not applied or crashed.
  case runtime_core.set(core, "watershed/tally", "k", json.int(1)) {
    Error(runtime_core.WrongChannelType(
      address: "watershed/tally",
      expected: channel.MapChannel,
      actual: channel.CounterChannel,
    )) -> Nil
    Ok(_)
    | Error(runtime_core.AckMismatch(_))
    | Error(runtime_core.InboundFailed(..))
    | Error(runtime_core.BadOperationContents(_))
    | Error(runtime_core.HistoryGap(_))
    | Error(runtime_core.UnsupportedJsonOtHistory(..))
    | Error(runtime_core.UnsupportedJsonOtSubmission(..))
    | Error(runtime_core.UnknownChannel(..))
    | Error(runtime_core.DuplicateAttach(..))
    | Error(runtime_core.WrongChannelType(..))
    | Error(runtime_core.OrMapModeMismatch(..))
    | Error(runtime_core.OrMapOperationFailed(..))
    | Error(runtime_core.TaskNotAssigned(..))
    | Error(runtime_core.DirectoryOperationFailed(..))
    | Error(runtime_core.SequenceCrdtOperationFailed(..))
    | Error(runtime_core.GCounterOperationFailed(..))
    | Error(runtime_core.TextCrdtOperationFailed(..))
    | Error(runtime_core.LwwRegisterOperationFailed(..))
    | Error(runtime_core.LwwMapOperationFailed(..))
    | Error(runtime_core.BadSummaryChannel(..))
    | Error(runtime_core.BadBootstrapSeed(..))
    | Error(runtime_core.ChannelBoundaryFailed(..))
    | Error(runtime_core.ContainerOperationFailed(..))
    | Error(runtime_core.TreeOperationFailed(..))
    | Error(runtime_core.EmptyTreeEditBatch) ->
      panic as "expected set on a counter channel to be rejected"
  }
  case runtime_core.delete(core, "watershed/tally", "k") {
    Error(runtime_core.WrongChannelType(..)) -> Nil
    Ok(_)
    | Error(runtime_core.AckMismatch(_))
    | Error(runtime_core.InboundFailed(..))
    | Error(runtime_core.BadOperationContents(_))
    | Error(runtime_core.HistoryGap(_))
    | Error(runtime_core.UnsupportedJsonOtHistory(..))
    | Error(runtime_core.UnsupportedJsonOtSubmission(..))
    | Error(runtime_core.UnknownChannel(..))
    | Error(runtime_core.DuplicateAttach(..))
    | Error(runtime_core.OrMapModeMismatch(..))
    | Error(runtime_core.OrMapOperationFailed(..))
    | Error(runtime_core.TaskNotAssigned(..))
    | Error(runtime_core.DirectoryOperationFailed(..))
    | Error(runtime_core.SequenceCrdtOperationFailed(..))
    | Error(runtime_core.GCounterOperationFailed(..))
    | Error(runtime_core.TextCrdtOperationFailed(..))
    | Error(runtime_core.LwwRegisterOperationFailed(..))
    | Error(runtime_core.LwwMapOperationFailed(..))
    | Error(runtime_core.BadSummaryChannel(..))
    | Error(runtime_core.BadBootstrapSeed(..))
    | Error(runtime_core.ChannelBoundaryFailed(..))
    | Error(runtime_core.ContainerOperationFailed(..))
    | Error(runtime_core.TreeOperationFailed(..))
    | Error(runtime_core.EmptyTreeEditBatch) ->
      panic as "expected delete on a counter channel to be rejected"
  }
  case runtime_core.clear(core, "watershed/tally") {
    Error(runtime_core.WrongChannelType(..)) -> Nil
    Ok(_)
    | Error(runtime_core.AckMismatch(_))
    | Error(runtime_core.InboundFailed(..))
    | Error(runtime_core.BadOperationContents(_))
    | Error(runtime_core.HistoryGap(_))
    | Error(runtime_core.UnsupportedJsonOtHistory(..))
    | Error(runtime_core.UnsupportedJsonOtSubmission(..))
    | Error(runtime_core.UnknownChannel(..))
    | Error(runtime_core.DuplicateAttach(..))
    | Error(runtime_core.OrMapModeMismatch(..))
    | Error(runtime_core.OrMapOperationFailed(..))
    | Error(runtime_core.TaskNotAssigned(..))
    | Error(runtime_core.DirectoryOperationFailed(..))
    | Error(runtime_core.SequenceCrdtOperationFailed(..))
    | Error(runtime_core.GCounterOperationFailed(..))
    | Error(runtime_core.TextCrdtOperationFailed(..))
    | Error(runtime_core.LwwRegisterOperationFailed(..))
    | Error(runtime_core.LwwMapOperationFailed(..))
    | Error(runtime_core.BadSummaryChannel(..))
    | Error(runtime_core.BadBootstrapSeed(..))
    | Error(runtime_core.ChannelBoundaryFailed(..))
    | Error(runtime_core.ContainerOperationFailed(..))
    | Error(runtime_core.TreeOperationFailed(..))
    | Error(runtime_core.EmptyTreeEditBatch) ->
      panic as "expected clear on a counter channel to be rejected"
  }
  // And the counter verb on a map channel likewise.
  case runtime_core.increment(core, "watershed/root", 1) {
    Error(runtime_core.WrongChannelType(
      address: "watershed/root",
      expected: channel.CounterChannel,
      actual: channel.MapChannel,
    )) -> Nil
    Ok(_)
    | Error(runtime_core.AckMismatch(_))
    | Error(runtime_core.InboundFailed(..))
    | Error(runtime_core.BadOperationContents(_))
    | Error(runtime_core.HistoryGap(_))
    | Error(runtime_core.UnsupportedJsonOtHistory(..))
    | Error(runtime_core.UnsupportedJsonOtSubmission(..))
    | Error(runtime_core.UnknownChannel(..))
    | Error(runtime_core.DuplicateAttach(..))
    | Error(runtime_core.WrongChannelType(..))
    | Error(runtime_core.OrMapModeMismatch(..))
    | Error(runtime_core.OrMapOperationFailed(..))
    | Error(runtime_core.TaskNotAssigned(..))
    | Error(runtime_core.DirectoryOperationFailed(..))
    | Error(runtime_core.SequenceCrdtOperationFailed(..))
    | Error(runtime_core.GCounterOperationFailed(..))
    | Error(runtime_core.TextCrdtOperationFailed(..))
    | Error(runtime_core.LwwRegisterOperationFailed(..))
    | Error(runtime_core.LwwMapOperationFailed(..))
    | Error(runtime_core.BadSummaryChannel(..))
    | Error(runtime_core.BadBootstrapSeed(..))
    | Error(runtime_core.ChannelBoundaryFailed(..))
    | Error(runtime_core.ContainerOperationFailed(..))
    | Error(runtime_core.TreeOperationFailed(..))
    | Error(runtime_core.EmptyTreeEditBatch) ->
      panic as "expected increment on a map channel to be rejected"
  }
  // Reads on the wrong channel type return empty defaults.
  runtime_core.counter_value(core, "watershed/root")
  |> expect.to_equal(Error(Nil))
  runtime_core.get(core, "watershed/tally", "k") |> expect.to_equal(Error(Nil))
  runtime_core.entries(core, "watershed/tally") |> expect.to_equal([])
  runtime_core.keys(core, "watershed/tally") |> expect.to_equal([])
  runtime_core.size(core, "watershed/tally") |> expect.to_equal(0)
}

pub fn summary_captures_confirmed_counter_value_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      counter_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/tally",
        value: 0,
      ),
    )
  let #(core, _) =
    apply_tagged(
      core,
      counter_operation_message(
        address: "watershed/tally",
        client_id: other_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: counter_kernel.Increment(4),
      ),
    )
  let assert Ok(#(core, _, [_])) =
    runtime_core.increment(core, "watershed/tally", 3)

  // The optimistic read includes the un-acked increment; the summary only
  // captures the confirmed value.
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(7))
  checked.value(runtime_core.summary_channels(core))
  |> expect.to_equal([
    #("watershed/root", channel.MapSnapshot([])),
    #("watershed/tally", channel.CounterSnapshot(4)),
  ])
}

pub fn bootstrap_from_summary_with_counter_channel_test() -> Nil {
  let summary =
    runtime_core.Summary(
      sequence_number: 5,
      channels: [
        #(
          "watershed/root",
          channel.MapSnapshot([
            #("tally", handle.encode_handle("watershed/tally")),
          ]),
        ),
        #("watershed/tally", channel.CounterSnapshot(9)),
      ],
      members: [],
    )
  let core = case
    runtime_core.bootstrap(connected_message([], 5), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to complete"
  }
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(9))

  let #(core, events) =
    apply_tagged(
      core,
      counter_operation_message(
        address: "watershed/tally",
        client_id: other_client_id,
        sequence_number: 6,
        client_sequence_number: 1,
        operation: counter_kernel.Increment(2),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/tally",
      channel.CounterEvent(counter_kernel.Incremented(2, 11)),
    ),
  ])
  runtime_core.counter_value(core, "watershed/tally") |> expect.to_equal(Ok(11))
}

// ─────────────────────────────────────────────────────────────────────────────
// Register collection channels
// ─────────────────────────────────────────────────────────────────────────────

fn register_operation_message(
  address address: String,
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: register_map_kernel.WriteOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_register_map_envelope(address, operation)),
    ),
  )
}

fn register_attach_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  registers registers: List(#(String, register_map_kernel.Register)),
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_attach(
        address,
        channel.RegisterMapSnapshot(registers),
      )),
    ),
  )
}

fn register_version(
  value: Json,
  sequence_number: Int,
) -> register_map_kernel.VersionedValue {
  register_map_kernel.VersionedValue(value, sequence_number)
}

pub fn detached_register_write_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(
      core,
      "watershed/registers",
      channel.InitRegisterMap,
    )
    |> expect.to_be_ok

  let assert Ok(#(core, events, outbound)) =
    runtime_core.register_map_write(
      core,
      "watershed/registers",
      "station",
      json.string("A"),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/registers",
      channel.RegisterMapEvent(register_map_kernel.AtomicChanged(
        "station",
        json.string("A"),
        True,
      )),
    ),
    #(
      "watershed/registers",
      channel.RegisterMapEvent(register_map_kernel.VersionChanged(
        "station",
        json.string("A"),
        True,
      )),
    ),
  ])
  outbound |> expect.to_equal([])
  runtime_core.register_map_read(
    core,
    "watershed/registers",
    "station",
    register_map_kernel.Atomic,
  )
  |> expect.to_equal(Ok(json.string("A")))
}

pub fn register_map_attached_write_round_trips_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      register_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/registers",
        registers: [],
      ),
    )

  let assert Ok(#(core, events, [outbound])) =
    runtime_core.register_map_write(
      core,
      "watershed/registers",
      "station",
      json.string("A"),
    )
  events |> expect.to_equal([])
  decode_outbound_contents(outbound)
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/registers",
    operation: channel.RegisterMapOperation(register_map_kernel.Write(
      "station",
      json.string("A"),
      reference_sequence_number: 2,
    )),
  ))
  runtime_core.register_map_read(
    core,
    "watershed/registers",
    "station",
    register_map_kernel.Atomic,
  )
  |> expect.to_equal(Error(Nil))

  let #(core, events) =
    apply_tagged(
      core,
      register_operation_message(
        address: "watershed/registers",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 1,
        operation: register_map_kernel.Write(
          "station",
          json.string("A"),
          reference_sequence_number: 2,
        ),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/registers",
      channel.RegisterMapEvent(register_map_kernel.AtomicChanged(
        "station",
        json.string("A"),
        True,
      )),
    ),
    #(
      "watershed/registers",
      channel.RegisterMapEvent(register_map_kernel.VersionChanged(
        "station",
        json.string("A"),
        True,
      )),
    ),
  ])
  runtime_core.register_map_read(
    core,
    "watershed/registers",
    "station",
    register_map_kernel.Atomic,
  )
  |> expect.to_equal(Ok(json.string("A")))
  core.in_flight |> expect.to_equal([])
}

pub fn register_map_ack_with_wrong_shape_is_fatal_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let #(core, _) =
    apply_tagged(
      core,
      register_attach_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/registers",
        registers: [],
      ),
    )
  let assert Ok(#(core, _, [_])) =
    runtime_core.register_map_write(
      core,
      "watershed/registers",
      "station",
      json.string("A"),
    )

  runtime_core.handle_sequenced(
    core,
    register_operation_message(
      address: "watershed/registers",
      client_id: our_client_id,
      sequence_number: 3,
      client_sequence_number: 1,
      operation: register_map_kernel.Write(
        "station",
        json.string("B"),
        reference_sequence_number: 2,
      ),
    ),
  )
  |> expect_error(is_ack_mismatch)
}

pub fn bootstrap_from_summary_with_register_map_test() -> Nil {
  let version = register_version(json.string("Survey"), 5)
  let summary =
    runtime_core.Summary(
      sequence_number: 5,
      channels: [
        #("watershed/root", channel.MapSnapshot([])),
        #(
          "watershed/registers",
          channel.RegisterMapSnapshot([
            #("station", register_map_kernel.Register(version, [version])),
          ]),
        ),
      ],
      members: [],
    )
  let core = case
    runtime_core.bootstrap(connected_message([], 5), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to complete"
  }
  runtime_core.register_map_read(
    core,
    "watershed/registers",
    "station",
    register_map_kernel.Atomic,
  )
  |> expect.to_equal(Ok(json.string("Survey")))

  let #(core, events) =
    apply_tagged(
      core,
      register_operation_message(
        address: "watershed/registers",
        client_id: other_client_id,
        sequence_number: 6,
        client_sequence_number: 1,
        operation: register_map_kernel.Write(
          "station",
          json.string("Remote"),
          reference_sequence_number: 5,
        ),
      ),
    )
  events
  |> expect.to_equal([
    #(
      "watershed/registers",
      channel.RegisterMapEvent(register_map_kernel.AtomicChanged(
        "station",
        json.string("Remote"),
        False,
      )),
    ),
    #(
      "watershed/registers",
      channel.RegisterMapEvent(register_map_kernel.VersionChanged(
        "station",
        json.string("Remote"),
        False,
      )),
    ),
  ])
  runtime_core.register_map_versions(core, "watershed/registers", "station")
  |> expect.to_equal(Ok([json.string("Remote")]))
}

// ─────────────────────────────────────────────────────────────────────────────
// Generic owed-operations buffer (reaction auto-submit infra)
// ─────────────────────────────────────────────────────────────────────────────

pub fn owed_operation_is_auto_submitted_after_sequenced_batch_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  // A reacting kernel arm would return this from `channel.apply_remote`; inject
  // it directly to exercise the generic buffer without a producing kernel.
  let owed = channel.MapOperation(Set("owed", json.int(9)))
  let core = runtime_core.enqueue_owed(core, "watershed/root", [owed])

  // A remote operation drives a sequenced batch; `collect_released_operations`
  // then drains the owed buffer, stamping the follow-up with a fresh CSN +
  // in-flight entry.
  let assert Ok(#(core, ingested)) =
    runtime_core.handle_sequenced(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 5,
        operation: Set("trigger", json.int(1)),
      ),
    )

  // Exactly one auto-submitted operation: the owed MapOperation, stamped with
  // client sequence number 1 (the first free client sequence number) and
  // reference sequence number = the batch's last-seen sequence number.
  let assert [outbound] = ingested.outbound
  outbound.client_sequence_number |> expect.to_equal(1)
  outbound.reference_sequence_number |> expect.to_equal(2)
  decode_outbound_contents(outbound)
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/root",
    operation: owed,
  ))

  // It is recorded in-flight so the ordinary ack path reclaims it, ...
  pending_items(core)
  |> expect.to_equal([
    runtime_core.InFlightOperation(
      client_id: our_client_id,
      client_sequence_number: 1,
      address: "watershed/root",
      operation: owed,
      meta: channel.NoMeta,
    ),
  ])
  core.next_client_sequence_number |> expect.to_equal(2)

  // ... and it is auto-submit only — not applied locally (it applies when it
  // comes back sequenced).
  root_has(core, "owed") |> expect.to_equal(False)
}

pub fn multiple_owed_operations_drain_in_order_with_sequential_client_sequence_numbers_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  let first = channel.MapOperation(Set("first", json.int(1)))
  let second = channel.MapOperation(Set("second", json.int(2)))
  // Two separate enqueues accumulate (append) on the same channel.
  let core = runtime_core.enqueue_owed(core, "watershed/root", [first])
  let core = runtime_core.enqueue_owed(core, "watershed/root", [second])

  let assert Ok(#(core, ingested)) =
    runtime_core.handle_sequenced(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 2,
        client_sequence_number: 5,
        operation: Set("trigger", json.int(1)),
      ),
    )

  list.map(ingested.outbound, fn(operation) {
    #(operation.client_sequence_number, decode_outbound_contents(operation))
  })
  |> expect.to_equal([
    #(1, DecodedChannelOperation(address: "watershed/root", operation: first)),
    #(2, DecodedChannelOperation(address: "watershed/root", operation: second)),
  ])
  core.next_client_sequence_number |> expect.to_equal(3)
}

// ─────────────────────────────────────────────────────────────────────────────
// Text channels
// ─────────────────────────────────────────────────────────────────────────────

fn text_operation_message(
  address address: String,
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  operation operation: text_crdt_kernel.TextCrdtOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_channel_envelope(
        address,
        channel.TextCrdtOperation(operation),
      )),
    ),
  )
}

fn text_attach_message(
  client_id client_id: String,
  sequence_number sequence_number: Int,
  client_sequence_number client_sequence_number: Int,
  address address: String,
  snapshot snapshot: channel.Snapshot,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(client_id),
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
    message_type: "op",
    contents: json_to_dynamic(
      expect.to_be_ok(wire_op.encode_attach(address, snapshot)),
    ),
  )
}

/// A sequenced (acknowledged) `TextCrdtState` seeded with `value`, authored by a
/// throwaway replica id — used to build attach/summary fixtures.
fn seeded_text(value: String) -> text_crdt_kernel.TextCrdtState {
  let state = text_crdt_kernel.new(replica_id.new("seed"))
  case value {
    "" -> state
    _ -> {
      let assert Ok(#(
        state,
        _,
        Some(text_crdt_kernel.Submission(operation, message_id)),
      )) = text_crdt_kernel.insert(state, 0, value)
      let assert Ok(state) =
        text_crdt_kernel.ack_local_with_message_id(state, operation, message_id)
      state
    }
  }
}

/// A `TextCrdtOperation` authored by a completely independent, empty replica —
/// standing in for a genuinely concurrent remote edit, mirroring
/// `remote_tally_operation`'s use of a fresh kernel instance.
fn remote_text_insert_operation(
  index: Int,
  value: String,
) -> text_crdt_kernel.TextCrdtOperation {
  let state = text_crdt_kernel.new(replica_id.new(other_client_id))
  let assert Ok(#(_, _, Some(text_crdt_kernel.Submission(operation, _)))) =
    text_crdt_kernel.insert(state, index, value)
  operation
}

pub fn text_create_detached_reports_text_type_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok

  runtime_core.require_channel_type(
    core,
    "watershed/doc",
    channel.TextCrdtChannel,
  )
  |> expect.to_equal(Ok(Nil))
  runtime_core.text_crdt_value(core, "watershed/doc") |> expect.to_equal("")
  runtime_core.text_crdt_length(core, "watershed/doc") |> expect.to_equal(0)
}

pub fn text_mutation_on_wrong_channel_type_is_rejected_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/tally", channel.InitCounter)
    |> expect.to_be_ok

  runtime_core.text_crdt_insert(core, "watershed/tally", 0, "x")
  |> expect.to_equal(
    Error(runtime_core.WrongChannelType(
      "watershed/tally",
      expected: channel.TextCrdtChannel,
      actual: channel.CounterChannel,
    )),
  )
}

pub fn text_mutation_on_missing_channel_is_unknown_channel_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  runtime_core.text_crdt_insert(core, "watershed/missing", 0, "x")
  |> expect.to_equal(
    Error(runtime_core.UnknownChannel(
      address: "watershed/missing",
      sequence_number: 1,
    )),
  )
}

pub fn text_reads_default_for_missing_or_wrong_channel_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/tally", channel.InitCounter)
    |> expect.to_be_ok

  runtime_core.text_crdt_value(core, "watershed/missing") |> expect.to_equal("")
  runtime_core.text_crdt_length(core, "watershed/missing") |> expect.to_equal(0)
  runtime_core.text_crdt_value(core, "watershed/tally") |> expect.to_equal("")
  runtime_core.text_crdt_length(core, "watershed/tally") |> expect.to_equal(0)
}

pub fn detached_text_insert_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hello")
  events
  |> expect.to_equal([
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("hello")),
    ),
  ])
  outbound |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc")
  |> expect.to_equal("hello")
  runtime_core.text_crdt_length(core, "watershed/doc") |> expect.to_equal(5)
}

pub fn detached_text_delete_range_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hello")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_delete_range(core, "watershed/doc", 1, 3)
  events
  |> expect.to_equal([
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("hlo")),
    ),
  ])
  outbound |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc") |> expect.to_equal("hlo")
}

pub fn detached_text_replace_range_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hello")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_replace_range(core, "watershed/doc", 0, 1, "H")
  events
  |> expect.to_equal([
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("Hello")),
    ),
  ])
  outbound |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc")
  |> expect.to_equal("Hello")
}

pub fn detached_text_append_produces_no_outbound_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hello")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_append(core, "watershed/doc", " world")
  events
  |> expect.to_equal([
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("hello world")),
    ),
  ])
  outbound |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc")
  |> expect.to_equal("hello world")
}

pub fn detached_text_valid_empty_edits_are_true_no_operations_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abc")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 1, "")
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc") |> expect.to_equal("abc")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_delete_range(core, "watershed/doc", 1, 1)
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc") |> expect.to_equal("abc")

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_replace_range(core, "watershed/doc", 2, 2, "")
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  runtime_core.text_crdt_value(core, "watershed/doc") |> expect.to_equal("abc")

  let assert Ok(#(_core, events, outbound)) =
    runtime_core.text_crdt_append(core, "watershed/doc", "")
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
}

pub fn text_insert_out_of_bounds_is_text_operation_failed_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok

  runtime_core.text_crdt_insert(core, "watershed/doc", 5, "x")
  |> expect.to_equal(
    Error(runtime_core.TextCrdtOperationFailed(
      "watershed/doc",
      "insert index 5 outside 0..0",
    )),
  )
}

pub fn text_delete_range_out_of_bounds_is_text_operation_failed_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abc")

  runtime_core.text_crdt_delete_range(core, "watershed/doc", 1, 10)
  |> expect.to_equal(
    Error(runtime_core.TextCrdtOperationFailed(
      "watershed/doc",
      "delete range 1..10 invalid for length 3",
    )),
  )
}

pub fn text_replace_range_out_of_bounds_is_text_operation_failed_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abc")

  runtime_core.text_crdt_replace_range(core, "watershed/doc", 0, 10, "x")
  |> expect.to_equal(
    Error(runtime_core.TextCrdtOperationFailed(
      "watershed/doc",
      "replace range 0..10 invalid for length 3",
    )),
  )
}

pub fn text_optimistic_reads_value_length_substring_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hi 👋 world")

  runtime_core.text_crdt_value(core, "watershed/doc")
  |> expect.to_equal("hi 👋 world")
  runtime_core.text_crdt_length(core, "watershed/doc") |> expect.to_equal(10)
  runtime_core.text_crdt_substring(core, "watershed/doc", 0, 2)
  |> expect.to_equal(Ok("hi"))
  runtime_core.text_crdt_substring(core, "watershed/doc", 3, 4)
  |> expect.to_equal(Ok("👋"))
  runtime_core.text_crdt_substring(core, "watershed/doc", 0, 10)
  |> expect.to_equal(Ok("hi 👋 world"))
}

pub fn text_substring_invalid_range_is_explicit_error_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abc")

  runtime_core.text_crdt_substring(core, "watershed/doc", 2, 1)
  |> expect.to_equal(Error("substring range 2..1 invalid for length 3"))
}

pub fn text_substring_missing_channel_is_explicit_error_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  runtime_core.text_crdt_substring(core, "watershed/missing", 0, 1)
  |> expect.to_equal(Error(
    "text_crdt_substring requires a TextCrdt channel at watershed/missing, found none",
  ))
}

pub fn text_attach_via_handle_then_operations_round_trip_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok

  // Storing the handle attaches the (still-empty) text with its optimistic
  // state.
  let assert Ok(#(core, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "doc",
      handle.encode_handle("watershed/doc"),
    )
  let assert [attach_outbound, root_outbound] =
    list.map(outbound, decode_outbound_contents)
  let assert DecodedAttach(address: "watershed/doc", snapshot: attach_snapshot) =
    attach_outbound
  let assert channel.TextCrdtSummary(attach_text) = attach_snapshot
  text_crdt_kernel.from_sequenced(attach_text, replica_id.new("test-loader"))
  |> text_crdt_kernel.value
  |> expect.to_equal("")
  root_outbound
  |> expect.to_equal(DecodedChannelOperation(
    address: "watershed/root",
    operation: channel.MapOperation(Set(
      "doc",
      handle.encode_handle("watershed/doc"),
    )),
  ))

  // Server echoes both; the acks retire them silently.
  let #(core, events) =
    apply_tagged(
      core,
      text_attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/doc",
        snapshot: attach_snapshot,
      ),
    )
  events |> expect.to_equal([])
  let #(core, _) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/root",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("doc", handle.encode_handle("watershed/doc")),
      ),
    )
  core.in_flight |> expect.to_equal([])

  // An attached insert goes on the wire with the next CSN, tagged with
  // TextCrdtMeta so the ack path can match it FIFO.
  let assert Ok(#(core, events, [outbound_operation])) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hello")
  events
  |> expect.to_equal([
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("hello")),
    ),
  ])
  outbound_operation.client_sequence_number |> expect.to_equal(3)
  let assert DecodedChannelOperation(
    address: "watershed/doc",
    operation: channel.TextCrdtOperation(own_operation),
  ) = decode_outbound_contents(outbound_operation)

  // A concurrent remote insert from an independent replica, also anchored at
  // the shared document start, merges into the optimistic view.
  let remote_operation = remote_text_insert_operation(0, "hi ")
  let #(core, events) =
    apply_tagged(
      core,
      text_operation_message(
        address: "watershed/doc",
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 1,
        operation: remote_operation,
      ),
    )
  let assert [
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged(_)),
    ),
  ] = events
  // Total grapheme count is order-independent: both concurrent inserts
  // landed somewhere in the merged optimistic text.
  runtime_core.text_crdt_length(core, "watershed/doc") |> expect.to_equal(8)

  // Our own echo retires the pending insert without events (ack transparency).
  let #(core, events) =
    apply_tagged(
      core,
      text_operation_message(
        address: "watershed/doc",
        client_id: our_client_id,
        sequence_number: 5,
        client_sequence_number: 3,
        operation: own_operation,
      ),
    )
  events |> expect.to_equal([])
  core.in_flight |> expect.to_equal([])
  runtime_core.text_crdt_length(core, "watershed/doc") |> expect.to_equal(8)
}

pub fn text_attached_empty_edit_leaves_runtime_counters_untouched_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "seed")
  let assert Ok(#(core, _, outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "doc",
      handle.encode_handle("watershed/doc"),
    )
  let assert [attach_outbound, _] = list.map(outbound, decode_outbound_contents)
  let assert DecodedAttach(address: "watershed/doc", snapshot: attach_snapshot) =
    attach_outbound
  let #(core, _) =
    apply_tagged(
      core,
      text_attach_message(
        client_id: our_client_id,
        sequence_number: 2,
        client_sequence_number: 1,
        address: "watershed/doc",
        snapshot: attach_snapshot,
      ),
    )
  let #(core, _) =
    apply_tagged(
      core,
      channel_operation_message(
        address: "watershed/root",
        client_id: our_client_id,
        sequence_number: 3,
        client_sequence_number: 2,
        operation: Set("doc", handle.encode_handle("watershed/doc")),
      ),
    )

  let before_client_sequence_number = core.next_client_sequence_number
  let before_in_flight = core.in_flight

  let assert Ok(#(core, events, outbound)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 2, "")
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  core.next_client_sequence_number
  |> expect.to_equal(before_client_sequence_number)
  core.in_flight |> expect.to_equal(before_in_flight)
  runtime_core.text_crdt_value(core, "watershed/doc") |> expect.to_equal("seed")
}

pub fn text_summary_round_trip_reload_with_new_replica_test() -> Nil {
  let seeded = seeded_text("hello")
  let summary =
    runtime_core.Summary(
      sequence_number: 5,
      channels: [
        #("watershed/root", channel.MapSnapshot([])),
        #("watershed/doc", channel.TextCrdtSummary(seeded.sequenced)),
      ],
      members: [],
    )
  let core = case
    runtime_core.bootstrap(connected_message([], 5), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to complete"
  }
  runtime_core.text_crdt_value(core, "watershed/doc")
  |> expect.to_equal("hello")

  // The reloaded channel's sequenced summary is rebranded to the connecting
  // client's replica id (so future local deltas use the correct author),
  // even though the content and its original authorship are unchanged.
  let assert [
    #("watershed/root", channel.MapSnapshot([])),
    #("watershed/doc", document_snapshot),
  ] = checked.value(runtime_core.summary_channels(core))
  let assert channel.TextCrdtSummary(reloaded) = document_snapshot
  text_crdt_kernel.from_sequenced(reloaded, replica_id.new("checker"))
  |> text_crdt_kernel.value
  |> expect.to_equal("hello")

  // A further attached edit stamps against the loaded replica's identity and
  // the summary's sequence number.
  let assert Ok(#(core, events, [outbound_operation])) =
    runtime_core.text_crdt_append(core, "watershed/doc", "!")
  events
  |> expect.to_equal([
    #(
      "watershed/doc",
      channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("hello!")),
    ),
  ])
  outbound_operation.reference_sequence_number |> expect.to_equal(5)
  runtime_core.text_crdt_value(core, "watershed/doc")
  |> expect.to_equal("hello!")
}

pub fn text_anchor_at_and_resolve_track_position_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "hello")

  let assert Ok(anchor) =
    runtime_core.text_crdt_anchor_at(core, "watershed/doc", 5, After)

  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "say ")
  runtime_core.text_crdt_resolve_anchor(core, "watershed/doc", anchor)
  |> expect.to_equal(Ok(9))
}

pub fn text_start_and_end_anchors_track_boundaries_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abc")

  runtime_core.text_crdt_resolve_anchor(
    core,
    "watershed/doc",
    runtime_core.text_crdt_start_anchor(),
  )
  |> expect.to_equal(Ok(0))
  runtime_core.text_crdt_resolve_anchor(
    core,
    "watershed/doc",
    runtime_core.text_crdt_end_anchor(),
  )
  |> expect.to_equal(Ok(3))

  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_append(core, "watershed/doc", "de")
  runtime_core.text_crdt_resolve_anchor(
    core,
    "watershed/doc",
    runtime_core.text_crdt_end_anchor(),
  )
  |> expect.to_equal(Ok(5))
}

pub fn text_anchor_at_out_of_bounds_is_explicit_error_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abc")

  runtime_core.text_crdt_anchor_at(core, "watershed/doc", 4, Before)
  |> expect.to_equal(Error("anchor index 4 outside 0..3"))
}

pub fn text_anchor_at_missing_channel_is_explicit_error_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  runtime_core.text_crdt_anchor_at(core, "watershed/missing", 0, Before)
  |> expect.to_equal(Error(
    "text_crdt_anchor_at requires a TextCrdt channel at watershed/missing, found none",
  ))
}

pub fn text_resolve_anchor_missing_channel_is_explicit_error_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)

  runtime_core.text_crdt_resolve_anchor(
    core,
    "watershed/missing",
    runtime_core.text_crdt_start_anchor(),
  )
  |> expect.to_equal(Error(
    "text_crdt_resolve_anchor requires a TextCrdt channel at watershed/missing, found none",
  ))
}

pub fn text_anchor_json_round_trips_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  let core =
    runtime_core.create_detached(core, "watershed/doc", channel.InitTextCrdt)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.text_crdt_insert(core, "watershed/doc", 0, "abcde")

  let assert Ok(anchor) =
    runtime_core.text_crdt_anchor_at(core, "watershed/doc", 2, After)
  let assert Ok(decoded) =
    runtime_core.text_crdt_anchor_from_json(
      json.to_string(runtime_core.text_crdt_anchor_to_json(anchor)),
    )
  runtime_core.text_crdt_resolve_anchor(core, "watershed/doc", decoded)
  |> expect.to_equal(Ok(2))
  decoded |> expect.to_equal(anchor)
}

pub fn text_anchor_from_json_rejects_malformed_json_test() -> Nil {
  // Empty input always yields a stable, target-independent error variant.
  case runtime_core.text_crdt_anchor_from_json("") {
    Error(detail) -> {
      // Must carry the human-readable context prefix.
      detail
      |> expect.to_equal("invalid anchor JSON: unexpected end of input")
      // Must not expose a raw debug/inspect representation.
      let contains_debug_repr = string.contains(detail, "DecodeError(")
      contains_debug_repr |> expect.to_equal(False)
    }
    Ok(_) -> panic as "expected malformed anchor JSON to fail"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Automatic summarization policy (SB3)
// ─────────────────────────────────────────────────────────────────────────────

fn summarize_message(
  sequence_number sequence_number: Int,
  by by: String,
) -> types.SequencedDocumentMessage(Dynamic) {
  sequenced_message(
    client_id: Some(by),
    sequence_number: sequence_number,
    client_sequence_number: 7,
    message_type: "summarize",
    contents: json_to_dynamic(
      json.object([
        #("handle", json.string("tree-1")),
        #("message", json.string("watershed summary")),
        #("parents", json.array([], json.string)),
        #("head", json.string("")),
      ]),
    ),
  )
}

fn summary_response_message(
  sequence_number: Int,
  proposal_sequence_number: Int,
  response: String,
) -> types.SequencedDocumentMessage(Dynamic) {
  let fields = case response {
    "summaryAck" -> [#("handle", json.string("commit-1"))]
    _ -> [#("message", json.string("Summary parent is not the published head"))]
  }
  sequenced_message(
    client_id: None,
    sequence_number: sequence_number,
    client_sequence_number: -1,
    message_type: response,
    contents: json_to_dynamic(
      json.object([
        #(
          "summaryProposal",
          json.object([
            #("summarySequenceNumber", json.int(proposal_sequence_number)),
          ]),
        ),
        ..fields
      ]),
    ),
  )
}

pub fn bootstrap_from_a_summary_seeds_the_local_checkpoint_test() -> Nil {
  // A client that bootstrapped from a blob captured at SN 5 has, by
  // definition, zero operations to summarize: the checkpoint *is* where it
  // started.
  let summary = root_summary(5, [#("die", json.int(4))])
  let core = case
    runtime_core.bootstrap(connected_message([], 5), summary: Some(summary))
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected summary bootstrap to succeed"
  }

  runtime_core.operations_since_summary(core) |> expect.to_equal(0)

  let #(core, _) =
    apply(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 6,
        client_sequence_number: 1,
        operation: Set("post", json.int(1)),
      ),
    )
  runtime_core.operations_since_summary(core) |> expect.to_equal(1)
}

pub fn bootstrap_without_a_summary_counts_from_zero_test() -> Nil {
  // No checkpoint has ever been written, so every operation in the log is
  // outstanding — which is exactly the condition the policy exists to end.
  let core = bootstrap(initial_messages: [], checkpoint: 3)
  runtime_core.operations_since_summary(core) |> expect.to_equal(3)
}

pub fn bootstrap_summary_context_seeds_the_published_head_test() -> Nil {
  let connected =
    message.ConnectedMessage(
      ..connected_message([], 5),
      summary_context: Some(summary.SummaryContext("commit-1", 5)),
    )
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap(connected, summary: Some(root_summary(5, [])))
  core.summary_head |> expect.to_equal(Some("commit-1"))
}

pub fn building_a_first_summary_uses_no_parent_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 12)
  let #(core, outbound) =
    runtime_core.build_summarize(
      core,
      handle: "tree-1",
      message: "watershed summary",
      reference_sequence_number: 12,
    )
  runtime_core.operations_since_summary(core) |> expect.to_equal(12)
  decode.run(
    json_to_dynamic(outbound.contents),
    decode.at(["head"], decode.string),
  )
  |> expect.to_equal(Ok(""))
  decode.run(
    json_to_dynamic(outbound.contents),
    decode.at(["parents"], decode.list(decode.string)),
  )
  |> expect.to_equal(Ok([]))
}

pub fn building_a_later_summary_uses_the_published_head_test() -> Nil {
  let core =
    runtime_core.Core(
      ..bootstrap(initial_messages: [], checkpoint: 12),
      summary_head: Some("commit-1"),
    )
  let #(_, outbound) =
    runtime_core.build_summarize(
      core,
      handle: "tree-2",
      message: "watershed summary",
      reference_sequence_number: 12,
    )
  decode.run(
    json_to_dynamic(outbound.contents),
    decode.at(["head"], decode.string),
  )
  |> expect.to_equal(Ok("commit-1"))
  decode.run(
    json_to_dynamic(outbound.contents),
    decode.at(["parents"], decode.list(decode.string)),
  )
  |> expect.to_equal(Ok(["commit-1"]))
}

pub fn summary_proposal_waits_for_publication_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 3)
  let #(core, events) =
    apply_summary(
      core,
      summarize_message(sequence_number: 4, by: our_client_id),
    )
  events
  |> expect.to_equal([
    runtime_core.SummaryProposalSequenced(Some(our_client_id), 7, 4),
  ])
  runtime_core.operations_since_summary(core) |> expect.to_equal(4)

  let #(core, events) =
    apply_summary(core, summary_response_message(5, 4, "summaryAck"))
  events
  |> expect.to_equal([runtime_core.SummaryPublished(4, "commit-1")])
  core.summary_head |> expect.to_equal(Some("commit-1"))
  runtime_core.operations_since_summary(core) |> expect.to_equal(1)
}

pub fn rejected_summary_does_not_advance_the_checkpoint_test() -> Nil {
  let core = bootstrap(initial_messages: [], checkpoint: 3)
  let #(core, _) =
    apply_summary(
      core,
      summarize_message(sequence_number: 4, by: our_client_id),
    )
  let #(core, events) =
    apply_summary(core, summary_response_message(5, 4, "summaryNack"))
  events
  |> expect.to_equal([
    runtime_core.SummaryRejected(4, "Summary parent is not the published head"),
  ])
  core.summary_head |> expect.to_equal(None)
  runtime_core.operations_since_summary(core) |> expect.to_equal(5)
}

pub fn wants_summary_crosses_at_the_threshold_test() -> Nil {
  let policy = summary_policy.policy() |> summary_policy.with_threshold(4)

  let core = bootstrap(initial_messages: [], checkpoint: 3)
  runtime_core.wants_summary(core, policy) |> expect.to_be_false()

  let #(core, _) =
    apply(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 4,
        client_sequence_number: 1,
        operation: Set("a", json.int(1)),
      ),
    )
  runtime_core.wants_summary(core, policy) |> expect.to_be_true()
}

pub fn wants_summary_is_false_with_unacknowledged_edits_test() -> Nil {
  // Summarizing captures confirmed state, so an un-acked local edit would be
  // silently absent from the blob. `summarize` itself refuses in this state;
  // the policy must not even ask.
  let policy = summary_policy.policy() |> summary_policy.with_threshold(1)
  let core = bootstrap(initial_messages: [], checkpoint: 3)
  let #(core, _, _) = root_set(core, "pending", json.int(1))

  runtime_core.wants_summary(core, policy) |> expect.to_be_false()
}

pub fn wants_summary_is_false_with_a_gap_in_flight_test() -> Nil {
  // A buffered future operation means a `requestOps` round is outstanding: the
  // confirmed state is a prefix of what the server has already sequenced.
  // `is_synced` does not cover this, which is why the policy has its own
  // predicate.
  let policy = summary_policy.policy() |> summary_policy.with_threshold(1)
  let core = bootstrap(initial_messages: [], checkpoint: 3)
  let #(core, _, request) =
    ingest(
      core,
      map_operation_message(
        client_id: other_client_id,
        sequence_number: 9,
        client_sequence_number: 1,
        operation: Set("far", json.int(1)),
      ),
    )
  request |> expect.to_equal(Some(3))

  runtime_core.wants_summary(core, policy) |> expect.to_be_false()
}

pub fn wants_summary_is_false_while_replaying_test() -> Nil {
  // A client catching up after a reconnect has nothing in flight and nothing
  // buffered — `replaying` is the only thing disqualifying it, which is what
  // makes this the discriminating case. Summarizing here would record the
  // room as of the pre-reconnect checkpoint and call it now.
  let policy = summary_policy.policy() |> summary_policy.with_threshold(1)
  let core = bootstrap(initial_messages: [], checkpoint: 3)
  runtime_core.wants_summary(core, policy) |> expect.to_be_true()

  let assert Ok(core) =
    runtime_core.adopt_reconnect(
      core,
      reconnect_connected(client_id: reconnect_client_id, checkpoint: 12),
    )
  runtime_core.wants_summary(core, policy) |> expect.to_be_false()

  runtime_core.go_live(core)
  |> runtime_core.wants_summary(policy)
  |> expect.to_be_true()
}

pub fn summary_jitter_is_per_client_and_inside_the_window_test() -> Nil {
  // Every client in a room crosses the threshold on the same operation. A delay
  // derived from the client id spreads the attempts without an RNG, so the
  // first summary to land cancels the rest.
  let policy =
    summary_policy.policy() |> summary_policy.with_jitter_milliseconds(1000)
  let ours = bootstrap(initial_messages: [], checkpoint: 1)
  let theirs = case
    runtime_core.bootstrap(
      reconnect_connected(client_id: other_client_id, checkpoint: 1),
      summary: None,
    )
  {
    Ok(runtime_core.Complete(core)) -> core
    Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
      panic as "expected bootstrap to succeed"
  }

  let ours_jitter = runtime_core.summary_jitter_milliseconds(ours, policy)
  let theirs_jitter = runtime_core.summary_jitter_milliseconds(theirs, policy)

  { ours_jitter >= 0 } |> expect.to_be_true()
  { ours_jitter < 1000 } |> expect.to_be_true()
  { theirs_jitter >= 0 } |> expect.to_be_true()
  { theirs_jitter < 1000 } |> expect.to_be_true()
  { ours_jitter != theirs_jitter } |> expect.to_be_true()
}

pub fn consecutive_client_ids_spread_across_the_window_test() -> Nil {
  // The property the window exists for. A server hands out ids in sequence, so
  // a plain `id % window` would put a whole room within milliseconds of each
  // other and every one of them would summarize. Ten adjacent ids must land in
  // distinct thirds-of-a-second buckets across a 3 second window.
  let policy =
    summary_policy.policy() |> summary_policy.with_jitter_milliseconds(3000)
  let buckets =
    [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
    |> list.map(fn(n) {
      let core = case
        runtime_core.bootstrap(
          reconnect_connected(
            client_id: "default_doc_" <> int.to_string(n),
            checkpoint: 1,
          ),
          summary: None,
        )
      {
        Ok(runtime_core.Complete(core)) -> core
        Ok(runtime_core.MissingPrefix(..)) | Error(_) ->
          panic as "expected bootstrap to succeed"
      }
      runtime_core.summary_jitter_milliseconds(core, policy) / 300
    })
    |> list.unique

  { list.length(buckets) >= 8 } |> expect.to_be_true()
}

pub fn a_zero_jitter_window_fires_immediately_test() -> Nil {
  // Turning jitter off must not divide by zero.
  let policy =
    summary_policy.policy() |> summary_policy.with_jitter_milliseconds(0)
  let core = bootstrap(initial_messages: [], checkpoint: 1)
  runtime_core.summary_jitter_milliseconds(core, policy) |> expect.to_equal(0)
}

pub fn policy_defaults_are_stated_once_test() -> Nil {
  // The defaults are the shipped policy; a change here is a behaviour change.
  let policy = summary_policy.policy()
  summary_policy.policy_threshold(policy) |> expect.to_equal(500)
  summary_policy.policy_jitter_milliseconds(policy) |> expect.to_equal(3000)
}
