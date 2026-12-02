import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect
import watershed/tree/checked_test as checked

import signet/types as token
import spillway/message
import spillway/types
import watershed/channel
import watershed/handle
import watershed/runtime_core.{type Core}
import watershed/two_p_set_kernel
import watershed/wire/op as wire_op

const client_id = "default_doc_1"

fn connected_message() -> message.ConnectedMessage(dynamic.Dynamic) {
  message.ConnectedMessage(
    claims: token.TokenClaims(
      document_id: "doc",
      scopes: [token.DocRead, token.DocWrite],
      tenant_id: "default",
      user: token.User(id: "user", properties: dict.new()),
      issued_at: 0,
      expiration: 0,
      version: "1.0",
      jti: None,
    ),
    client_id: client_id,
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
    initial_messages: [],
    initial_signals: [],
    supported_versions: ["^0.1.0"],
    supported_features: dict.new(),
    version: "^0.1.0",
    timestamp: None,
    checkpoint_sequence_number: Some(1),
    epoch: None,
    relay_service_agent: None,
    summary_context: None,
  )
}

fn bootstrap() -> Core {
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap(connected_message(), summary: None)
  core
}

pub fn detached_two_p_set_attaches_and_then_emits_delta_operations_test() -> Nil {
  let address = "watershed/set-1"
  let core =
    bootstrap()
    |> runtime_core.create_detached(address, channel.InitTwoPSet)
    |> expect.to_be_ok

  let assert Ok(#(core, events, outbound)) =
    runtime_core.two_p_set_add(core, address, "stake-3")
  events
  |> expect.to_equal([
    #(address, channel.TwoPSetEvent(two_p_set_kernel.ElementAdded("stake-3"))),
  ])
  outbound |> expect.to_equal([])
  runtime_core.two_p_set_values(core, address) |> expect.to_equal(["stake-3"])

  let assert Ok(#(core, _, attach_outbound)) =
    runtime_core.set(
      core,
      "watershed/root",
      "markers",
      handle.encode_handle(address),
    )
  attach_outbound |> list.length |> expect.to_equal(2)

  let assert Ok(#(_core, events, [operation])) =
    runtime_core.two_p_set_remove(core, address, "stake-3")
  events
  |> expect.to_equal([
    #(address, channel.TwoPSetEvent(two_p_set_kernel.ElementRemoved("stake-3"))),
  ])
  let encoded = json.to_string(operation.contents)
  let assert Ok(raw) = json.parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation(decoded_address, _)) =
    wire_op.decode_operation_contents(raw)
  decoded_address |> expect.to_equal(address)
  encoded
  |> string.contains("\"type\":\"twoPSetRemove\"")
  |> expect.to_be_true()
  encoded |> string.contains("\"element\":\"stake-3\"") |> expect.to_be_true()
}

pub fn two_p_set_snapshot_round_trips_test() -> Nil {
  let #(state, _, add_operation, _) =
    two_p_set_kernel.add(two_p_set_kernel.new(), "stake-3")
  let assert Ok(state) = two_p_set_kernel.ack_local(state, add_operation)
  let #(state, _, remove_operation, _) =
    two_p_set_kernel.remove(state, "stake-3")
  let assert Ok(state) = two_p_set_kernel.ack_local(state, remove_operation)
  let snapshot = channel.TwoPSetSnapshot(state.sequenced)
  let encoded = checked.value(channel.encode_snapshot(snapshot))
  let assert Ok(decoded) =
    json.parse(
      json.to_string(encoded),
      checked.value(channel.snapshot_decoder(channel.TwoPSetChannel)),
    )

  channel.same_snapshot(snapshot, decoded) |> expect.to_be_true()
}
