//// Codec tests for `watershed/wire`.
////
//// Inbound fixtures mirror the exact frames floodgate produces:
//// - `connect_document_success` from `session.ex` `build_connected_response`
//// - sequenced operations from spillway `session_logic.build_sequenced_op` (9
////   keys, `metadata: null`, nullable `clientId`)
//// - nacks from `document_channel.ex` `push_nack`
////
//// Outbound expectations mirror what the server / TS driver accept:
//// - `connect_document` requires `tenantId`, `id`, `client`, `mode`, `token`
//// - `submitOp` is `{clientId, messageBatches: [[operation]]}` with
////   per-operation keys as in `leveeDeltaConnection.ts` `submitCore`

import watershed/tree/checked_test as checked

import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import test_support/expect

import signet/types as token
import spillway/message
import spillway/nack
import spillway/summary as protocol_summary
import spillway/types

import lattice_core/replica_id
import lattice_core/version_vector
import lattice_maps/crdt
import lattice_maps/lww_map
import lattice_maps/or_map
import lattice_registers/lww_register
import lattice_sequence/sequence
import lattice_text/text
import watershed/channel
import watershed/claims_kernel
import watershed/counter_kernel
import watershed/fifo_work_queue_kernel
import watershed/fluid_ids
import watershed/g_counter_kernel
import watershed/lww_map_kernel
import watershed/lww_register_kernel
import watershed/map_kernel.{Clear, Delete, Set}
import watershed/or_map_kernel
import watershed/pact_map_kernel
import watershed/pn_counter_kernel
import watershed/register_map_kernel
import watershed/sequence_crdt_kernel
import watershed/text_crdt_kernel
import watershed/wire
import watershed/wire/fluid_container
import watershed/wire/fluid_document
import watershed/wire/op as wire_op
import watershed/wire/socket
import watershed/wire/summary
import watershed/wire/summary_blob

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

fn parse(text: String, decoder: decode.Decoder(t)) -> t {
  case json.parse(text, decoder) {
    Ok(value) -> value
    Error(_) -> panic as { "fixture failed to decode: " <> text }
  }
}

pub fn or_map_member_operations_round_trip_and_validate_intent_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.OrSetMode)
  let assert Ok(#(state, _, add)) =
    or_map_kernel.p2p_add_member(state, "doc", "draft")
  let assert Ok(#(state, _, remove_member)) =
    or_map_kernel.p2p_remove_member(state, "doc", "draft")
  let assert Ok(#(_, _, remove_key)) = or_map_kernel.p2p_remove(state, "doc")
  list.each([add, remove_member, remove_key], fn(operation) {
    let encoded = wire_op.encode_or_map_operation(operation) |> json.to_string
    json.parse(encoded, wire_op.or_map_operation_decoder())
    |> expect.to_equal(Ok(operation))
    json.parse(
      string.replace(encoded, "\"key\":\"doc\"", "\"key\":\"other\""),
      wire_op.or_map_operation_decoder(),
    )
    |> result.is_error
    |> expect.to_be_true
  })
  let encoded = wire_op.encode_or_map_operation(add) |> json.to_string
  list.each(
    [
      string.replace(encoded, "\"member\":\"draft\"", "\"member\":\"other\""),
      string.replace(encoded, "\"member\":\"draft\"", "\"member\":7"),
      string.replace(encoded, "orMapAddMember", "orMapRemoveMember"),
      string.replace(encoded, "orMapAddMember", "orMapRemove"),
    ],
    fn(raw) {
      json.parse(raw, wire_op.or_map_operation_decoder())
      |> result.is_error
      |> expect.to_be_true
    },
  )
}

pub fn or_map_member_wire_rejects_wrong_spec_and_legacy_set_intent_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.TallyMode)
  let assert Ok(#(_, _, or_map_kernel.Increment(_, _, delta))) =
    or_map_kernel.p2p_increment(state, "doc", 1)
  let invalid = or_map_kernel.AddMember("doc", "draft", delta)
  json.parse(
    wire_op.encode_or_map_operation(invalid) |> json.to_string,
    wire_op.or_map_operation_decoder(),
  )
  |> result.is_error
  |> expect.to_be_true
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.OrSetMode)
  let assert Ok(#(_, _, or_map_kernel.AddMember(_, _, delta))) =
    or_map_kernel.p2p_add_member(state, "doc", "draft")
  list.each(
    [
      or_map_kernel.Increment("doc", 1, delta),
      or_map_kernel.SetRegister("doc", "draft", 1, delta),
    ],
    fn(operation) {
      json.parse(
        wire_op.encode_or_map_operation(operation) |> json.to_string,
        wire_op.or_map_operation_decoder(),
      )
      |> result.is_error
      |> expect.to_be_true
    },
  )
  let raw_delta = json.to_string(or_map.delta_to_json(delta))
  list.each(
    [
      string.replace(raw_delta, "\"v\":2", "\"v\":9"),
      string.replace(raw_delta, "or_map_delta", "or_map"),
    ],
    fn(raw) {
      raw |> expect.to_not_equal(raw_delta)
      let encoded =
        json.object([
          #("type", json.string("orMapAddMember")),
          #("key", json.string("doc")),
          #("member", json.string("draft")),
          #("delta", json.string(raw)),
        ])
        |> json.to_string
      json.parse(encoded, wire_op.or_map_operation_decoder())
      |> result.is_error
      |> expect.to_be_true
    },
  )
}

pub fn or_map_set_snapshot_raw_validation_precedes_native_decoding_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.OrSetMode)
  let assert Ok(#(state, _, _)) =
    or_map_kernel.p2p_add_member(state, "doc", "draft")
  let raw = or_map.to_json(or_map_kernel.optimistic(state)) |> json.to_string
  let snapshot =
    channel.OrMapSnapshot(
      or_map_kernel.OrSetMode,
      or_map_kernel.optimistic(state),
    )
  json.parse(raw, checked.value(channel.snapshot_decoder(channel.OrMapChannel)))
  |> expect.to_equal(Ok(snapshot))
  let assert Ok([entry]) =
    json.parse(
      raw,
      decode.at(["state", "entries"], decode.list(wire.json_value_decoder())),
    )
  let assert Ok(leaf) =
    json.parse(
      json.to_string(entry),
      decode.field("value", decode.string, decode.success),
    )
  let encoded_leaf = json.string(leaf) |> json.to_string
  let invalid_leaves = [
    string.replace(leaf, "\"type\":\"or_set\"", "\"type\":\"g_set\""),
    string.replace(leaf, "\"v\":3", "\"v\":99"),
    string.replace(leaf, "\"counter\":1", "\"counter\":0"),
    string.replace(leaf, "\"counter\":1", "\"counter\":9007199254740992"),
    string.replace(leaf, "\"counter\":1", "\"counter\":\"1\""),
    string.replace(leaf, "\"c\":1", "\"c\":0"),
    string.replace(leaf, "\"c\":1", "\"c\":-1"),
  ]
  list.each(invalid_leaves, fn(invalid) {
    invalid |> expect.to_not_equal(leaf)
    let malformed =
      string.replace(raw, encoded_leaf, json.string(invalid) |> json.to_string)
    json.parse(
      malformed,
      checked.value(channel.snapshot_decoder(channel.OrMapChannel)),
    )
    |> result.is_error
    |> expect.to_be_true
  })
  let assert Ok(spec) =
    json.parse(raw, decode.at(["state", "spec"], decode.string))
  list.each(
    [
      string.replace(raw, "\"type\":\"or_map\"", "\"type\":\"or_map_delta\""),
      string.replace(raw, "\"v\":3", "\"v\":99"),
      string.replace(raw, json.to_string(json.string(spec)), "7"),
      string.replace(
        raw,
        json.to_string(json.string(spec)),
        crdt.spec_to_json_with(crdt.GSetSpec, json.string)
          |> json.to_string
          |> json.string
          |> json.to_string,
      ),
      string.replace(
        raw,
        "\"entries\":[",
        "\"entries\":[" <> json.to_string(entry) <> ",",
      ),
      string.replace(raw, encoded_leaf, "7"),
    ],
    fn(malformed) {
      malformed |> expect.to_not_equal(raw)
      json.parse(
        malformed,
        checked.value(channel.snapshot_decoder(channel.OrMapChannel)),
      )
      |> result.is_error
      |> expect.to_be_true
    },
  )
}

pub fn or_map_set_delta_raw_duplicate_keys_rejected_for_member_and_legacy_remove_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.OrSetMode)
  let assert Ok(#(state, _, add)) =
    or_map_kernel.p2p_add_member(state, "doc", "draft")
  let assert Ok(#(_, _, remove_member)) =
    or_map_kernel.p2p_remove_member(state, "doc", "draft")
  let assert Ok(#(_, _, remove_key)) = or_map_kernel.p2p_remove(state, "doc")
  list.each([add, remove_member, remove_key], fn(operation) {
    let encoded = wire_op.encode_or_map_operation(operation) |> json.to_string
    let assert Ok(delta) =
      json.parse(encoded, decode.field("delta", decode.string, decode.success))
    let assert Ok([value]) =
      json.parse(
        delta,
        decode.at(["state", "entries"], decode.list(wire.json_value_decoder())),
      )
    let duplicate =
      string.replace(
        delta,
        "\"entries\":[",
        "\"entries\":[" <> json.to_string(value) <> ",",
      )
    duplicate |> expect.to_not_equal(delta)
    let malformed =
      string.replace(
        encoded,
        json.string(delta) |> json.to_string,
        json.string(duplicate) |> json.to_string,
      )
    json.parse(malformed, wire_op.or_map_operation_decoder())
    |> result.is_error
    |> expect.to_be_true
  })
}

pub fn or_map_set_wire_accepts_leaf_with_other_members_history_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.OrSetMode)
  let assert Ok(#(state, _, _)) =
    or_map_kernel.p2p_add_member(state, "doc", "draft")
  let assert Ok(#(state, _, operation)) =
    or_map_kernel.p2p_add_member(state, "doc", "reviewed")
  round_trip_or_map_operation(operation)
  let assert Ok(#(_, _, operation)) =
    or_map_kernel.p2p_remove_member(state, "doc", "draft")
  round_trip_or_map_operation(operation)
}

pub fn or_map_member_shapes_include_key_member_and_operation_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("writer"), or_map_kernel.OrSetMode)
  let assert Ok(#(_, _, or_map_kernel.AddMember(_, _, delta))) =
    or_map_kernel.p2p_add_member(state, "doc", "draft")
  let ours =
    channel.OrMapOperation(or_map_kernel.AddMember("doc", "draft", delta))
  channel.same_shape(ours, ours) |> expect.to_be_true
  list.each(
    [
      or_map_kernel.AddMember("other", "draft", delta),
      or_map_kernel.AddMember("doc", "other", delta),
      or_map_kernel.RemoveMember("doc", "draft", delta),
      or_map_kernel.Remove("doc", delta),
    ],
    fn(other) {
      channel.same_shape(ours, channel.OrMapOperation(other))
      |> expect.to_be_false
    },
  )
  let ours =
    channel.OrMapOperation(or_map_kernel.RemoveMember("doc", "draft", delta))
  channel.same_shape(ours, ours) |> expect.to_be_true
  list.each(
    [
      or_map_kernel.RemoveMember("other", "draft", delta),
      or_map_kernel.RemoveMember("doc", "other", delta),
    ],
    fn(other) {
      channel.same_shape(ours, channel.OrMapOperation(other))
      |> expect.to_be_false
    },
  )
}

pub fn lww_register_operation_round_trips_test() -> Nil {
  let assert Ok(#(_, _, operation)) =
    lww_register_kernel.p2p_set(
      lww_register_kernel.new(replica_id.new("writer")),
      "hello",
      100,
    )
  let encoded =
    expect.to_be_ok(wire_op.encode_lww_register_envelope(
      "watershed/cell",
      operation,
    ))
  json.parse(json.to_string(encoded), wire_op.lww_register_envelope_decoder())
  |> expect.to_equal(Ok(#("watershed/cell", operation)))
  json.parse(
    wire_op.encode_lww_register_operation(operation) |> json.to_string,
    decode.field("type", decode.string, decode.success),
  )
  |> expect.to_equal(Ok("lwwRegisterSet"))
}

pub fn lww_register_wire_rejects_malformed_fragments_and_intent_test() -> Nil {
  let valid =
    "{\"type\":\"lww_register\",\"v\":2,\"state\":{\"value\":\"hello\",\"timestamp\":100,\"replica_id\":\"writer\"}}"
  let malformed = [
    "not json",
    string.replace(valid, "\"v\":2", "\"v\":1"),
    string.replace(valid, "\"v\":2", "\"v\":3"),
    string.replace(valid, "lww_register", "mv_register"),
    string.replace(valid, "\"timestamp\":100", "\"timestamp\":-1"),
    string.replace(valid, "\"timestamp\":100", "\"timestamp\":9007199254740992"),
    string.replace(valid, "\"timestamp\":100", "\"timestamp\":1.5"),
    string.replace(valid, "\"timestamp\":100", "\"timestamp\":\"100\""),
    string.replace(valid, "\"value\":\"hello\"", "\"value\":7"),
    string.replace(valid, ",\"replica_id\":\"writer\"", ""),
    string.replace(valid, "\"replica_id\":\"writer\"", "\"replica_id\":null"),
    string.replace(valid, "\"replica_id\":\"writer\"", "\"replica_id\":\"\""),
  ]
  malformed
  |> list.each(fn(delta) {
    json.parse(
      lww_write_json("lwwRegisterSet", "hello", 100, json.string(delta)),
      wire_op.lww_register_operation_decoder(),
    )
    |> result.is_error
    |> expect.to_be_true()
    json.parse(
      delta,
      checked.value(channel.snapshot_decoder(channel.LwwRegisterChannel)),
    )
    |> result.is_error
    |> expect.to_be_true()
  })
  [
    lww_write_json("set", "hello", 100, json.string(valid)),
    lww_write_json("lwwRegisterSet", "wrong", 100, json.string(valid)),
    lww_write_json("lwwRegisterSet", "hello", 101, json.string(valid)),
    lww_write_json("lwwRegisterSet", "hello", -1, json.string(valid)),
    lww_write_json("lwwRegisterSet", "hello", 100, json.object([])),
    "{\"type\":\"lwwRegisterSet\",\"value\":\"hello\",\"timestamp\":100}",
    lww_write_json(
      "lwwRegisterSet",
      "",
      0,
      json.string(
        lww_register.to_json(lww_register.new("", 0, replica_id.new("")))
        |> json.to_string,
      ),
    ),
  ]
  |> list.each(fn(encoded) {
    json.parse(encoded, wire_op.lww_register_operation_decoder())
    |> result.is_error
    |> expect.to_be_true()
  })
}

fn lww_write_json(
  tag: String,
  value: String,
  timestamp: Int,
  delta: json.Json,
) -> String {
  json.object([
    #("type", json.string(tag)),
    #("value", json.string(value)),
    #("timestamp", json.int(timestamp)),
    #("delta", delta),
  ])
  |> json.to_string
}

pub fn lww_map_wire_round_trips_and_rejects_mismatched_fragments_test() -> Nil {
  let replica = replica_id.new("writer")
  let empty = lww_map.new(replica, crdt.LwwRegisterSpec(""))
  let assert Ok(set_delta) =
    lww_map.set(
      empty,
      "k",
      crdt.CrdtLwwRegister(lww_register.new("", 10, replica)),
      10,
    )
  let assert Ok(remove_delta) = lww_map.remove(empty, "k", 11)
  let set = lww_map_kernel.Set("k", "", 10, set_delta)
  let remove = lww_map_kernel.Remove("k", 11, remove_delta)
  [#(set, "lwwMapSet"), #(remove, "lwwMapRemove")]
  |> list.each(fn(pair) {
    let encoded =
      expect.to_be_ok(wire_op.encode_lww_map_envelope("watershed/map", pair.0))
      |> json.to_string
    json.parse(encoded, wire_op.lww_map_envelope_decoder())
    |> expect.to_equal(Ok(#("watershed/map", pair.0)))
    json.parse(
      wire_op.encode_lww_map_operation(pair.0) |> json.to_string,
      decode.field("type", decode.string, decode.success),
    )
    |> expect.to_equal(Ok(pair.1))
  })
  let assert Ok(tombstone) = lww_map.remove(empty, "k", 10)
  let assert Ok(extra_tombstone) = lww_map.remove(tombstone, "extra", 10)
  [
    lww_map_kernel.Set("wrong", "", 10, set_delta),
    lww_map_kernel.Set("k", "wrong", 10, set_delta),
    lww_map_kernel.Set("k", "", 11, set_delta),
    lww_map_kernel.Set("k", "", 10, tombstone),
    lww_map_kernel.Remove("k", 10, set_delta),
    lww_map_kernel.Remove("k", 10, empty),
    lww_map_kernel.Remove("k", 10, extra_tombstone),
  ]
  |> list.each(fn(operation) {
    let assert Error(_) =
      json.parse(
        wire_op.encode_lww_map_operation(operation) |> json.to_string,
        wire_op.lww_map_operation_decoder(),
      )
    Nil
  })
  let valid =
    "{\"type\":\"lww_map\",\"v\":2,\"state\":{\"entries\":[{\"key\":\"k\",\"value\":null,\"timestamp\":10}],\"pruned_timestamp\":0}}"
  [
    "not json",
    string.replace(valid, "\"v\":2", "\"v\":3"),
    string.replace(valid, "lww_map", "or_map"),
    string.replace(valid, "\"timestamp\":10", "\"timestamp\":0"),
    string.replace(valid, "\"timestamp\":10", "\"timestamp\":9007199254740992"),
    string.replace(valid, "\"timestamp\":10", "\"timestamp\":1.5"),
    string.replace(valid, "\"value\":null", "\"value\":42"),
    string.replace(valid, "\"pruned_timestamp\":0", "\"pruned_timestamp\":1"),
    string.replace(valid, "\"v\":2", "\"v\":1")
      |> string.replace("\"pruned_timestamp\":0", "\"pruned_timestamp\":1"),
    string.replace(valid, "\"pruned_timestamp\":0", "\"pruned_timestamp\":null"),
    string.replace(
      valid,
      "{\"key\":\"k\",\"value\":null,\"timestamp\":10}",
      "{\"key\":\"k\",\"value\":null,\"timestamp\":10},{\"key\":\"k\",\"value\":\"v\",\"timestamp\":11}",
    ),
  ]
  |> list.each(fn(delta) {
    let raw =
      json.object([
        #("type", json.string("lwwMapRemove")),
        #("key", json.string("k")),
        #("timestamp", json.int(10)),
        #("delta", json.string(delta)),
      ])
      |> json.to_string
    let assert Error(_) = json.parse(raw, wire_op.lww_map_operation_decoder())
    let assert Error(_) =
      json.parse(
        delta,
        checked.value(channel.snapshot_decoder(channel.LwwMapChannel)),
      )
    Nil
  })
  let encoded = wire_op.encode_lww_map_operation(set) |> json.to_string
  let assert Error(_) =
    json.parse(
      string.replace(encoded, "lwwMapSet", "set"),
      wire_op.lww_map_operation_decoder(),
    )
  Nil
}

fn test_client() -> types.Client {
  types.Client(
    mode: types.WriteMode,
    details: types.ClientDetails(
      capabilities: types.ClientCapabilities(interactive: True),
      client_type: Some("browser"),
      environment: None,
      device: None,
    ),
    permission: [],
    user: token.User(id: "user-1", properties: dict.new()),
    scopes: ["doc:read", "doc:write"],
    timestamp: None,
  )
}

fn test_connect_message() -> message.ConnectMessage {
  message.ConnectMessage(
    tenant_id: "default",
    document_id: "dice",
    token: Some("jwt-token"),
    client: test_client(),
    versions: ["^0.1.0"],
    driver_version: None,
    mode: types.WriteMode,
    nonce: None,
    epoch: None,
    supported_features: None,
    relay_user_agent: None,
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// connect_document encoding
// ─────────────────────────────────────────────────────────────────────────────

pub fn encode_connect_document_has_required_fields_test() -> Nil {
  let encoded =
    socket.encode_connect_document(test_connect_message(), None)
    |> json.to_string

  encoded
  |> expect.to_equal(
    "{\"tenantId\":\"default\",\"id\":\"dice\",\"token\":\"jwt-token\","
    <> "\"client\":{\"mode\":\"write\","
    <> "\"details\":{\"capabilities\":{\"interactive\":true},\"type\":\"browser\"},"
    <> "\"permission\":[],\"user\":{\"id\":\"user-1\"},"
    <> "\"scopes\":[\"doc:read\",\"doc:write\"]},"
    <> "\"mode\":\"write\",\"versions\":[\"^0.1.0\"]}",
  )
}

pub fn encode_connect_document_includes_last_seen_sequence_number_test() -> Nil {
  let encoded =
    socket.encode_connect_document(test_connect_message(), Some(42))
    |> json.to_string

  // Reconnects carry lastSeenSequenceNumber so the server pushes catch-up.
  encoded
  |> string_contains("\"lastSeenSequenceNumber\":42")
  |> expect.to_be_true()
}

pub fn encode_connect_document_null_token_test() -> Nil {
  let connect = message.ConnectMessage(..test_connect_message(), token: None)
  socket.encode_connect_document(connect, None)
  |> json.to_string
  |> string_contains("\"token\":null")
  |> expect.to_be_true()
}

// ─────────────────────────────────────────────────────────────────────────────
// connect_document_success decoding
// ─────────────────────────────────────────────────────────────────────────────

fn connected_fixture() -> String {
  "{
    \"claims\": {
      \"documentId\": \"dice\",
      \"scopes\": [\"doc:read\", \"doc:write\"],
      \"tenantId\": \"default\",
      \"user\": {\"id\": \"user-1\"},
      \"iat\": 1000,
      \"exp\": 2000,
      \"ver\": \"1.0\"
    },
    \"clientId\": \"default_dice_1\",
    \"existing\": true,
    \"maxMessageSize\": 16000,
    \"mode\": \"write\",
    \"serviceConfiguration\": {\"blockSize\": 65536, \"maxMessageSize\": 16000},
    \"initialClients\": [
      {\"clientId\": \"default_dice_0\",
       \"client\": {\"mode\": \"write\",
                    \"details\": {\"capabilities\": {\"interactive\": true}},
                    \"permission\": [],
                    \"user\": {\"id\": \"user-0\"},
                    \"scopes\": []},
       \"mode\": \"write\"}
    ],
    \"initialMessages\": [
      {\"clientId\": \"default_dice_0\",
       \"sequenceNumber\": 1,
       \"minimumSequenceNumber\": 0,
       \"clientSequenceNumber\": 1,
       \"referenceSequenceNumber\": 0,
       \"type\": \"op\",
       \"contents\": {\"address\": \"root\",
                      \"contents\": {\"type\": \"set\", \"key\": \"die\",
                                     \"value\": {\"type\": \"Plain\", \"value\": 4}}},
       \"metadata\": null,
       \"timestamp\": 1234}
    ],
    \"initialSignals\": [],
    \"supportedVersions\": [\"^0.1.0\", \"^1.0.0\"],
    \"supportedFeatures\": {\"presence_v1\": true, \"pancakes\": \"yes\"},
    \"version\": \"^0.1.0\",
    \"checkpointSequenceNumber\": 1
  }"
}

pub fn supported_features_advertises_presence_test() -> Nil {
  let connected = parse(connected_fixture(), socket.connected_message_decoder())

  socket.supports_feature(
    connected.supported_features,
    socket.feature_presence_v1,
  )
  |> expect.to_be_true

  // A feature the server never mentions is unsupported...
  socket.supports_feature(connected.supported_features, "telepathy_v1")
  |> expect.to_be_false

  // ...and so is one whose value is not a boolean `true`. Guessing here would
  // send a server traffic it has no handler for.
  socket.supports_feature(connected.supported_features, "pancakes")
  |> expect.to_be_false
}

pub fn decode_connected_message_test() -> Nil {
  let connected = parse(connected_fixture(), socket.connected_message_decoder())

  connected.client_id |> expect.to_equal("default_dice_1")
  connected.existing |> expect.to_be_true()
  connected.max_message_size |> expect.to_equal(16_000)
  connected.mode |> expect.to_equal(types.WriteMode)
  connected.checkpoint_sequence_number |> expect.to_equal(Some(1))
  connected.version |> expect.to_equal("^0.1.0")
  connected.supported_versions |> expect.to_equal(["^0.1.0", "^1.0.0"])
  connected.claims.document_id |> expect.to_equal("dice")
  connected.claims.scopes |> expect.to_equal([token.DocRead, token.DocWrite])
  connected.claims.user.id |> expect.to_equal("user-1")
  connected.service_configuration.block_size |> expect.to_equal(65_536)

  let assert [initial_client] = connected.initial_clients
  initial_client.client_id |> expect.to_equal("default_dice_0")
  initial_client.client.user.id |> expect.to_equal("user-0")

  let assert [initial_operation] = connected.initial_messages
  initial_operation.sequence_number |> expect.to_equal(1)
  initial_operation.client_id |> expect.to_equal(Some("default_dice_0"))

  // A never-summarized document carries no summaryContext.
  connected.summary_context |> expect.to_equal(None)
}

pub fn decode_connected_message_rejects_unknown_scope_test() -> Nil {
  let fixture =
    connected_fixture()
    |> string.replace("doc:write", "future:scope")

  let _ =
    json.parse(fixture, socket.connected_message_decoder())
    |> expect.to_be_error()
  Nil
}

fn connected_summary_fixture(summary_fields: String) -> String {
  "{
    \"claims\": {\"documentId\": \"dice\", \"scopes\": [], \"tenantId\": \"default\",
                 \"user\": {\"id\": \"u\"}, \"iat\": 0, \"exp\": 0, \"ver\": \"1.0\"},
    \"clientId\": \"default_dice_2\",
    \"maxMessageSize\": 16000,
    \"mode\": \"write\",
    \"serviceConfiguration\": {\"blockSize\": 65536, \"maxMessageSize\": 16000},
    \"initialMessages\": [],
    \"version\": \"^0.1.0\",
    \"checkpointSequenceNumber\": 42,
    " <> summary_fields <> "
  }"
}

pub fn decode_connected_message_with_summary_context_test() -> Nil {
  let connected =
    connected_summary_fixture(
      "\"summaryContext\": {\"handle\": \"tree-abc\", \"sequenceNumber\": 40}",
    )
    |> parse(socket.connected_message_decoder())
  connected.summary_context
  |> expect.to_equal(
    Some(protocol_summary.SummaryContext(
      handle: "tree-abc",
      sequence_number: 40,
    )),
  )
}

pub fn decode_connected_message_with_flat_summary_fields_test() -> Nil {
  let connected =
    connected_summary_fixture(
      "\"summaryHandle\": \"commit-abc\", \"summarySequenceNumber\": 40",
    )
    |> parse(socket.connected_message_decoder())
  connected.summary_context
  |> expect.to_equal(
    Some(protocol_summary.SummaryContext(
      handle: "commit-abc",
      sequence_number: 40,
    )),
  )
}

pub fn empty_flat_summary_fields_mean_no_summary_test() -> Nil {
  let connected =
    connected_summary_fixture(
      "\"summaryHandle\": \"\", \"summarySequenceNumber\": 0",
    )
    |> parse(socket.connected_message_decoder())
  connected.summary_context |> expect.to_equal(None)
}

pub fn nested_summary_context_wins_over_flat_fields_test() -> Nil {
  let connected =
    connected_summary_fixture(
      "\"summaryContext\": {\"handle\": \"nested\", \"sequenceNumber\": 40},
       \"summaryHandle\": \"flat\", \"summarySequenceNumber\": 41",
    )
    |> parse(socket.connected_message_decoder())
  connected.summary_context
  |> expect.to_equal(
    Some(protocol_summary.SummaryContext(handle: "nested", sequence_number: 40)),
  )
}

pub fn partial_flat_summary_fields_are_invalid_test() -> Nil {
  [
    "\"summaryHandle\": \"commit-abc\"",
    "\"summarySequenceNumber\": 40",
  ]
  |> list.each(fn(fields) {
    let _ =
      connected_summary_fixture(fields)
      |> json.parse(socket.connected_message_decoder())
      |> expect.to_be_error()
    Nil
  })
}

pub fn summary_ack_decodes_test() -> Nil {
  let contents =
    json.object([
      #("handle", json.string("commit-abc")),
      #(
        "summaryProposal",
        json.object([#("summarySequenceNumber", json.int(41))]),
      ),
    ])
    |> json.to_string
    |> parse(decode.dynamic)
  summary.decode_message("summaryAck", contents)
  |> expect.to_equal(
    Ok(summary.Ack(proposal_sequence_number: 41, version_id: "commit-abc")),
  )
}

pub fn summary_nack_decodes_test() -> Nil {
  let contents =
    json.object([
      #(
        "summaryProposal",
        json.object([#("summarySequenceNumber", json.int(41))]),
      ),
      #("message", json.string("Summary parent is not the published head")),
    ])
    |> json.to_string
    |> parse(decode.dynamic)
  summary.decode_message("summaryNack", contents)
  |> expect.to_equal(
    Ok(summary.Nack(
      proposal_sequence_number: 41,
      reason: "Summary parent is not the published head",
    )),
  )
}

pub fn malformed_summary_responses_are_rejected_test() -> Nil {
  [
    #("summaryAck", json.object([])),
    #("summaryNack", json.object([])),
    #("op", json.object([])),
  ]
  |> list.each(fn(fixture) {
    let contents = fixture.1 |> json.to_string |> parse(decode.dynamic)
    summary.decode_message(fixture.0, contents) |> expect.to_be_error()
  })
}

pub fn encode_summarize_operation_test() -> Nil {
  let operation =
    wire_op.outbound_summarize_operation(
      client_sequence_number: 3,
      reference_sequence_number: 9,
      handle: "tree-abc",
      message: "watershed summary",
      parents: ["commit-1"],
      head: "commit-1",
    )
  let encoded =
    socket.encode_submit_operation("default_dice_1", [[operation]])
    |> json.to_string
  string_contains(encoded, "\"type\":\"summarize\"") |> expect.to_be_true()
  string_contains(encoded, "\"handle\":\"tree-abc\"") |> expect.to_be_true()
  string_contains(encoded, "\"head\":\"commit-1\"") |> expect.to_be_true()
  string_contains(encoded, "\"parents\":[\"commit-1\"]")
  |> expect.to_be_true()
  string_contains(encoded, "\"clientSequenceNumber\":3") |> expect.to_be_true()
}

pub fn decode_connect_error_test() -> Nil {
  let error =
    parse(
      "{\"code\": 401, \"message\": \"Token has expired\"}",
      socket.connect_error_decoder(),
    )
  error |> expect.to_equal(message.ConnectError(401, "Token has expired"))
}

// ─────────────────────────────────────────────────────────────────────────────
// ripple (ephemeral) codecs
// ─────────────────────────────────────────────────────────────────────────────

pub fn encode_submit_signal_v2_shape_test() -> Nil {
  let encoded =
    socket.encode_submit_ripple(
      client_id: "client-abc",
      ripple_type: "presence",
      content: json.object([
        #("selectedCell", json.string("r3c4")),
        #("editing", json.bool(True)),
      ]),
    )
    |> json.to_string
  string_contains(encoded, "\"clientId\":\"client-abc\"")
  |> expect.to_be_true()
  // V2 batch: a contentBatches array carrying {content, type}.
  string_contains(encoded, "\"contentBatches\":[{") |> expect.to_be_true()
  string_contains(encoded, "\"type\":\"presence\"") |> expect.to_be_true()
  string_contains(encoded, "\"selectedCell\":\"r3c4\"") |> expect.to_be_true()
  string_contains(encoded, "\"editing\":true") |> expect.to_be_true()
}

pub fn decode_signal_message_test() -> Nil {
  let ripple =
    parse(
      "{\"clientId\": \"client-xyz\",
        \"type\": \"presence\",
        \"content\": {\"selectedCell\": \"r0c0\"},
        \"clientConnectionNumber\": 4,
        \"referenceSequenceNumber\": 12}",
      socket.ripple_message_decoder(),
    )
  ripple.client_id |> expect.to_equal(Some("client-xyz"))
  ripple.signal_type |> expect.to_equal(Some("presence"))
  ripple.client_connection_number |> expect.to_equal(Some(4))
  ripple.reference_sequence_number |> expect.to_equal(Some(12))
  // Content stays Dynamic; confirm the nested field survives decoding.
  ripple.content
  |> decode.run(decode.at(["selectedCell"], decode.string))
  |> expect.to_equal(Ok("r0c0"))
}

pub fn decode_signal_message_minimal_test() -> Nil {
  // Server-originated ripples may omit clientId/type; content is required.
  let ripple = parse("{\"content\": {}}", socket.ripple_message_decoder())
  ripple.client_id |> expect.to_equal(None)
  ripple.signal_type |> expect.to_equal(None)
}

// ─────────────────────────────────────────────────────────────────────────────
// operation event decoding
// ─────────────────────────────────────────────────────────────────────────────

fn operation_event_fixture() -> String {
  "{
    \"documentId\": \"dice\",
    \"op\": [
      {\"clientId\": \"default_dice_1\",
       \"sequenceNumber\": 7,
       \"minimumSequenceNumber\": 3,
       \"clientSequenceNumber\": 2,
       \"referenceSequenceNumber\": 5,
       \"type\": \"op\",
       \"contents\": {\"type\":\"component\",\"contents\":{\"address\":\"watershed\",
         \"contents\":{\"type\":\"op\",\"content\":{\"address\":\"root\",
         \"contents\":{\"type\":\"delete\",\"key\":\"die\"}}}}},
       \"metadata\": null,
       \"timestamp\": 1234},
      {\"clientId\": null,
       \"sequenceNumber\": 8,
       \"minimumSequenceNumber\": 3,
       \"clientSequenceNumber\": -1,
       \"referenceSequenceNumber\": 7,
       \"type\": \"join\",
       \"contents\": {\"clientId\": \"default_dice_2\"},
       \"metadata\": null,
       \"timestamp\": 1235}
    ]
  }"
}

/// The same two messages as `operation_event_fixture`, in the shape floodgate
/// pushes: the bare array, with no enclosing `{documentId, operation}` object.
fn bare_operation_event_fixture() -> String {
  "[{\"clientId\":\"default_dice_1\",\"sequenceNumber\":7,\"minimumSequenceNumber\":3,\"clientSequenceNumber\":2,\"referenceSequenceNumber\":5,\"type\":\"op\",\"contents\":{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"root\",\"contents\":{\"type\":\"delete\",\"key\":\"die\"}}}}},\"metadata\":null,\"timestamp\":1234},{\"clientId\":null,\"sequenceNumber\":8,\"minimumSequenceNumber\":3,\"clientSequenceNumber\":-1,\"referenceSequenceNumber\":7,\"type\":\"join\",\"contents\":{\"clientId\":\"default_dice_2\"},\"metadata\":null,\"timestamp\":1235}]"
}

pub fn decode_operation_message_test() -> Nil {
  let operation_message =
    parse(operation_event_fixture(), socket.operation_message_decoder())

  operation_message.document_id |> expect.to_equal("dice")
  let assert [operation, join] = operation_message.ops

  operation.client_id |> expect.to_equal(Some("default_dice_1"))
  operation.sequence_number |> expect.to_equal(7)
  operation.client_sequence_number |> expect.to_equal(2)
  operation.message_type |> expect.to_equal("op")

  // System messages carry a null clientId and only advance
  // last_seen_sequence_number.
  join.client_id |> expect.to_equal(None)
  join.message_type |> expect.to_equal("join")
}

/// Floodgate pushes the `op` event as a bare array of sequenced messages
/// on every path (submit, join, leave, requestOps, summary), where levee
/// wrapped them in `{documentId, operation: [...]}`. Both shapes have to
/// decode: the sluice still emits the enclosing object, and so does a real
/// levee server.
pub fn decode_bare_operation_message_test() -> Nil {
  let operation_message =
    parse(bare_operation_event_fixture(), socket.operation_message_decoder())

  // Nothing in the runtime reads `document_id` — the bare shape simply has no
  // document id to carry, and the topic already established which document
  // this is.
  operation_message.document_id |> expect.to_equal("")
  let assert [operation, join] = operation_message.ops

  operation.client_id |> expect.to_equal(Some("default_dice_1"))
  operation.sequence_number |> expect.to_equal(7)
  operation.client_sequence_number |> expect.to_equal(2)
  operation.message_type |> expect.to_equal("op")

  join.client_id |> expect.to_equal(None)
  join.message_type |> expect.to_equal("join")
}

pub fn decode_map_envelope_from_sequenced_contents_test() -> Nil {
  let operation_message =
    parse(operation_event_fixture(), socket.operation_message_decoder())
  let assert [operation, _join] = operation_message.ops

  wire_op.decode_map_envelope(operation.contents)
  |> expect.to_equal(Ok(#("watershed/root", Delete("die"))))
}

// ─────────────────────────────────────────────────────────────────────────────
// map operation envelope round-trips
// ─────────────────────────────────────────────────────────────────────────────

fn round_trip_map_operation(operation: map_kernel.MapOperation) -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_map_envelope("watershed/root", operation))
    |> json.to_string
  let decoded = parse(encoded, wire_op.map_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/root", operation))
}

pub fn map_operation_set_round_trip_test() -> Nil {
  round_trip_map_operation(Set("die", json.int(4)))
}

pub fn map_operation_set_nested_value_round_trip_test() -> Nil {
  round_trip_map_operation(Set(
    "config",
    json.object([
      #("enabled", json.bool(True)),
      #("names", json.preprocessed_array([json.string("a"), json.null()])),
      #("ratio", json.float(0.5)),
    ]),
  ))
}

pub fn map_operation_delete_round_trip_test() -> Nil {
  round_trip_map_operation(Delete("die"))
}

pub fn map_operation_clear_round_trip_test() -> Nil {
  round_trip_map_operation(Clear)
}

pub fn map_operation_set_wire_shape_test() -> Nil {
  // Byte-identical to the TS `@fluidframework/map` operation format.
  expect.to_be_ok(wire_op.encode_map_envelope(
    "watershed/root",
    Set("die", json.int(4)),
  ))
  |> json.to_string
  |> expect.to_equal(
    "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"root\",\"contents\":{\"type\":\"set\",\"key\":\"die\",\"value\":{\"type\":\"Plain\",\"value\":4}}}}}}",
  )
}

pub fn map_operation_rejects_non_plain_value_test() -> Nil {
  let shared =
    "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"root\",\"contents\":{\"type\":\"set\",\"key\":\"k\",\"value\":{\"type\":\"Shared\",\"value\":\"handle\"}}}}}}"
  let _ =
    json.parse(shared, wire_op.map_envelope_decoder())
    |> expect.to_be_error()
  Nil
}

// ─────────────────────────────────────────────────────────────────────────────
// counter operation envelope round-trips
// ─────────────────────────────────────────────────────────────────────────────

fn round_trip_counter_operation(
  operation: counter_kernel.CounterOperation,
) -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_counter_envelope(
      "watershed/counter",
      operation,
    ))
    |> json.to_string
  let decoded = parse(encoded, wire_op.counter_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/counter", operation))
}

pub fn counter_operation_increment_round_trip_test() -> Nil {
  round_trip_counter_operation(counter_kernel.Increment(4))
}

pub fn counter_operation_negative_increment_round_trip_test() -> Nil {
  round_trip_counter_operation(counter_kernel.Increment(-3))
}

pub fn counter_operation_wire_shape_test() -> Nil {
  expect.to_be_ok(wire_op.encode_counter_envelope(
    "watershed/counter",
    counter_kernel.Increment(4),
  ))
  |> json.to_string
  |> expect.to_equal(
    "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"counter\",\"contents\":{\"type\":\"increment\",\"incrementAmount\":4}}}}}",
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// pn-counter operation envelope round-trips
// ─────────────────────────────────────────────────────────────────────────────

fn a_pn_counter_operation(amount: Int) -> pn_counter_kernel.PnCounterOperation {
  let #(_state, _events, operation, _id) =
    pn_counter_kernel.update(
      pn_counter_kernel.new(replica_id.new("wire-test")),
      amount,
    )
  operation
}

fn round_trip_pn_counter_operation(
  operation: pn_counter_kernel.PnCounterOperation,
) -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_pn_counter_envelope(
      "watershed/pnc",
      operation,
    ))
    |> json.to_string
  let decoded = parse(encoded, wire_op.pn_counter_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/pnc", operation))
}

pub fn pn_counter_operation_increment_round_trip_test() -> Nil {
  round_trip_pn_counter_operation(a_pn_counter_operation(7))
}

pub fn pn_counter_operation_decrement_round_trip_test() -> Nil {
  round_trip_pn_counter_operation(a_pn_counter_operation(-4))
}

// ─────────────────────────────────────────────────────────────────────────────
// g-counter operation envelope round-trips
// ─────────────────────────────────────────────────────────────────────────────

fn a_g_counter_operation(amount: Int) -> g_counter_kernel.GCounterOperation {
  let assert Ok(#(_state, _events, operation, _message_id)) =
    g_counter_kernel.increment(
      g_counter_kernel.new(replica_id.new("gc-replica")),
      amount,
    )
  operation
}

pub fn g_counter_operation_round_trip_test() -> Nil {
  let operation = a_g_counter_operation(7)
  let encoded =
    expect.to_be_ok(wire_op.encode_g_counter_envelope("watershed/gc", operation))
    |> json.to_string
  let decoded = parse(encoded, wire_op.g_counter_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/gc", operation))
}

pub fn g_counter_operation_rejects_a_negative_amount_test() -> Nil {
  let operation = a_g_counter_operation(7)
  let encoded =
    expect.to_be_ok(wire_op.encode_g_counter_envelope("watershed/gc", operation))
    |> json.to_string
    |> string.replace("\"amount\":7", "\"amount\":-7")
  json.parse(encoded, wire_op.g_counter_envelope_decoder())
  |> result.is_error
  |> expect.to_be_true()
}

pub fn g_counter_operation_rejects_a_missing_delta_test() -> Nil {
  json.parse(
    "{\"address\":\"gc\",\"type\":\"gCounterIncrement\",\"amount\":1}",
    wire_op.g_counter_envelope_decoder(),
  )
  |> result.is_error
  |> expect.to_be_true()
}

// ─────────────────────────────────────────────────────────────────────────────
// pact-map operation envelope round-trips
// ─────────────────────────────────────────────────────────────────────────────

fn round_trip_pact_map_operation(
  operation: pact_map_kernel.PactMapOperation,
) -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_pact_map_envelope("watershed/pm", operation))
    |> json.to_string
  let assert Ok(#(address, decoded)) =
    json.parse(encoded, wire_op.pact_map_envelope_decoder())
  address |> expect.to_equal("watershed/pm")
  // `Json` values are opaque and not reliably equal across a decode; compare
  // canonical re-encodings instead.
  json.to_string(wire_op.encode_pact_map_operation(decoded))
  |> expect.to_equal(
    json.to_string(wire_op.encode_pact_map_operation(operation)),
  )
}

pub fn pact_map_operation_set_round_trip_test() -> Nil {
  round_trip_pact_map_operation(pact_map_kernel.Set(
    "grade",
    Some(json.string("2.1%")),
    4,
  ))
}

pub fn pact_map_operation_set_tombstone_round_trip_test() -> Nil {
  round_trip_pact_map_operation(pact_map_kernel.Set("grade", None, 7))
}

pub fn pact_map_operation_set_null_value_round_trip_test() -> Nil {
  // `Some(null)` (a real null value) must stay distinct from `None` (delete).
  round_trip_pact_map_operation(pact_map_kernel.Set(
    "grade",
    Some(json.null()),
    2,
  ))
}

pub fn pact_map_operation_accept_round_trip_test() -> Nil {
  round_trip_pact_map_operation(pact_map_kernel.Accept("grade"))
}

// ─────────────────────────────────────────────────────────────────────────────
// FIFO work queue operation envelope round-trips
// ─────────────────────────────────────────────────────────────────────────────

pub fn fifo_work_queue_channel_wire_name_test() -> Nil {
  let queue = channel.FifoWorkQueueChannel
  channel.type_to_string(queue) |> expect.to_equal("fifoWorkQueue")
  channel.string_to_type("fifoWorkQueue") |> expect.to_equal(Ok(queue))
  channel.fluid_type_to_string(queue)
  |> expect.to_equal("org.watershed/fifoWorkQueue")
  channel.fluid_string_to_type("org.watershed/fifoWorkQueue")
  |> expect.to_equal(Ok(queue))
  channel.string_to_type("orderedCollection") |> expect.to_equal(Error(Nil))
  channel.fluid_string_to_type("org.watershed/orderedCollection")
  |> expect.to_equal(Error(Nil))
}

pub fn fifo_work_queue_operation_wire_names_test() -> Nil {
  let cases = [
    #(
      fifo_work_queue_kernel.Add(json.string("job")),
      "{\"type\":\"fifoWorkQueueAdd\",\"value\":\"job\"}",
      "{\"type\":\"orderedAdd\",\"value\":\"job\"}",
    ),
    #(
      fifo_work_queue_kernel.Acquire("acq-1"),
      "{\"type\":\"fifoWorkQueueAcquire\",\"acquireId\":\"acq-1\"}",
      "{\"type\":\"orderedAcquire\",\"acquireId\":\"acq-1\"}",
    ),
    #(
      fifo_work_queue_kernel.Complete("acq-1"),
      "{\"type\":\"fifoWorkQueueComplete\",\"acquireId\":\"acq-1\"}",
      "{\"type\":\"orderedComplete\",\"acquireId\":\"acq-1\"}",
    ),
    #(
      fifo_work_queue_kernel.Release("acq-1"),
      "{\"type\":\"fifoWorkQueueRelease\",\"acquireId\":\"acq-1\"}",
      "{\"type\":\"orderedRelease\",\"acquireId\":\"acq-1\"}",
    ),
  ]
  list.each(cases, fn(row) {
    let #(operation, current, legacy) = row
    wire_op.encode_fifo_work_queue_operation(operation)
    |> json.to_string
    |> expect.to_equal(current)
    let assert Ok(decoded) =
      json.parse(current, wire_op.fifo_work_queue_operation_decoder())
    wire_op.encode_fifo_work_queue_operation(decoded)
    |> json.to_string
    |> expect.to_equal(current)
    let assert Error(_) =
      json.parse(legacy, wire_op.fifo_work_queue_operation_decoder())
    Nil
  })
}

fn round_trip_fifo_work_queue_operation(
  operation: fifo_work_queue_kernel.FifoWorkQueueOperation,
) -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_fifo_work_queue_envelope(
      "watershed/oc",
      operation,
    ))
    |> json.to_string
  let assert Ok(#(address, decoded)) =
    json.parse(encoded, wire_op.fifo_work_queue_envelope_decoder())
  address |> expect.to_equal("watershed/oc")
  // `Json` values are opaque and not reliably equal across a decode; compare
  // canonical re-encodings instead.
  json.to_string(wire_op.encode_fifo_work_queue_operation(decoded))
  |> expect.to_equal(
    json.to_string(wire_op.encode_fifo_work_queue_operation(operation)),
  )
}

pub fn fifo_work_queue_operation_add_round_trip_test() -> Nil {
  round_trip_fifo_work_queue_operation(
    fifo_work_queue_kernel.Add(json.string("job")),
  )
}

pub fn fifo_work_queue_operation_acquire_round_trip_test() -> Nil {
  round_trip_fifo_work_queue_operation(fifo_work_queue_kernel.Acquire("acq-1"))
}

pub fn fifo_work_queue_operation_complete_round_trip_test() -> Nil {
  round_trip_fifo_work_queue_operation(fifo_work_queue_kernel.Complete("acq-1"))
}

pub fn fifo_work_queue_operation_release_round_trip_test() -> Nil {
  round_trip_fifo_work_queue_operation(fifo_work_queue_kernel.Release("acq-1"))
}

pub fn counter_operation_rejects_fractional_increment_test() -> Nil {
  let fractional =
    "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"counter\",\"contents\":{\"type\":\"increment\",\"incrementAmount\":1.5}}}}}"
  let _ =
    json.parse(fractional, wire_op.counter_envelope_decoder())
    |> expect.to_be_error()
  Nil
}

// ─────────────────────────────────────────────────────────────────────────────
// submitOp / requestOps / noop encoding
// ─────────────────────────────────────────────────────────────────────────────

pub fn encode_submit_operation_test() -> Nil {
  let operation =
    expect.to_be_ok(wire_op.outbound_channel_operation(
      address: "watershed/root",
      client_sequence_number: 1,
      reference_sequence_number: 5,
      operation: channel.MapOperation(Set("die", json.int(4))),
    ))

  socket.encode_submit_operation("default_dice_1", [[operation]])
  |> json.to_string
  |> expect.to_equal(
    "{\"clientId\":\"default_dice_1\",\"messageBatches\":[[{\"type\":\"op\",\"contents\":{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"root\",\"contents\":{\"type\":\"set\",\"key\":\"die\",\"value\":{\"type\":\"Plain\",\"value\":4}}}}}},\"clientSequenceNumber\":1,\"referenceSequenceNumber\":5}]]}",
  )
}

pub fn encode_request_operations_test() -> Nil {
  socket.encode_request_operations(from: 10)
  |> json.to_string
  |> expect.to_equal("{\"from\":10}")
}

pub fn encode_noop_test() -> Nil {
  socket.encode_noop("default_dice_1", reference_sequence_number: 12)
  |> json.to_string
  |> expect.to_equal(
    "{\"clientId\":\"default_dice_1\",\"referenceSequenceNumber\":12}",
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// nack decoding
// ─────────────────────────────────────────────────────────────────────────────

pub fn decode_nack_event_test() -> Nil {
  // Exact shape of document_channel.ex push_nack/4.
  let fixture =
    "{
      \"clientId\": \"\",
      \"nacks\": [
        {\"operation\": null,
         \"sequenceNumber\": -1,
         \"content\": {\"code\": 400,
                       \"type\": \"BadRequestError\",
                       \"message\": \"Client not connected\"}}
      ]
    }"

  let assert [rejected] = parse(fixture, socket.nacks_decoder())
  rejected.operation |> expect.to_equal(None)
  rejected.sequence_number |> expect.to_equal(-1)
  rejected.content.code |> expect.to_equal(400)
  rejected.content.error_type |> expect.to_equal(nack.BadRequestError)
  rejected.content.message |> expect.to_equal("Client not connected")
  rejected.content.retry_after |> expect.to_equal(None)
}

pub fn decode_nack_with_operation_test() -> Nil {
  let fixture =
    "{
      \"clientId\": \"\",
      \"nacks\": [
        {\"operation\": {\"type\": \"op\",
                         \"contents\": {\"address\": \"root\",
                                        \"contents\": {\"type\": \"clear\"}},
                         \"clientSequenceNumber\": 3,
                         \"referenceSequenceNumber\": 9},
         \"sequenceNumber\": 12,
         \"content\": {\"code\": 429,
                       \"type\": \"ThrottlingError\",
                       \"message\": \"Rate limit exceeded\",
                       \"retryAfter\": 5}}
      ]
    }"

  let assert [nacked] = parse(fixture, socket.nacks_decoder())
  nacked.sequence_number |> expect.to_equal(12)
  nacked.content.error_type |> expect.to_equal(nack.ThrottlingError)
  nacked.content.retry_after |> expect.to_equal(Some(5))
  let assert Some(operation) = nacked.operation
  operation.client_sequence_number |> expect.to_equal(3)
  operation.message_type |> expect.to_equal("op")
}

// ─────────────────────────────────────────────────────────────────────────────
// JSON value decoding (Dynamic → Json)
// ─────────────────────────────────────────────────────────────────────────────

pub fn json_value_decoder_round_trips_scalars_test() -> Nil {
  ["4", "4.5", "true", "null", "\"text\"", "[1,2,3]"]
  |> list_each(fn(text) {
    parse(text, wire.json_value_decoder())
    |> json.to_string
    |> expect.to_equal(text)
  })
}

pub fn json_value_decoder_handles_objects_test() -> Nil {
  // Object key order is not preserved through Erlang maps, so compare
  // decoded structure rather than strings.
  let text = "{\"a\": 1, \"b\": [true, null]}"
  let decoded = parse(text, wire.json_value_decoder()) |> json.to_string
  let normalized = parse(decoded, wire.json_value_decoder()) |> json.to_string
  decoded |> expect.to_equal(normalized)
  string_contains(decoded, "\"a\":1") |> expect.to_be_true()
  string_contains(decoded, "\"b\":[true,null]") |> expect.to_be_true()
}

// ─────────────────────────────────────────────────────────────────────────────
// Local helpers
// ─────────────────────────────────────────────────────────────────────────────

fn string_contains(haystack: String, needle: String) -> Bool {
  string.contains(does: haystack, contain: needle)
}

fn list_each(items: List(a), run: fn(a) -> b) -> Nil {
  list.each(items, run)
}

fn simple_sequence_value() -> json.Json {
  json.object([#("name", json.string("Ada"))])
}

fn noncanonical_nested_sequence_value() -> json.Json {
  json.object([
    #("zebra", json.string("tail")),
    #(
      "alpha",
      json.object([
        #("omega", json.string("last")),
        #(
          "middle",
          json.preprocessed_array([
            json.string("Countess"),
            json.object([
              #("beta", json.int(2)),
              #("alpha", json.bool(True)),
            ]),
          ]),
        ),
        #(
          "details",
          json.object([
            #(
              "history",
              json.preprocessed_array([
                json.int(1815),
                json.object([
                  #("zeta", json.null()),
                  #("tags", json.preprocessed_array([json.string("math")])),
                ]),
              ]),
            ),
          ]),
        ),
      ]),
    ),
  ])
}

fn sample_sequence_insert_operation() -> sequence_crdt_kernel.SequenceCrdtOperation {
  let assert Ok(#(_, _, operation, _)) =
    sequence_crdt_kernel.insert(
      sequence_crdt_kernel.new(replica_id.new("client-a")),
      0,
      simple_sequence_value(),
    )
  operation
}

fn sample_sequence_delete_operation() -> sequence_crdt_kernel.SequenceCrdtOperation {
  let state = sequence_crdt_kernel.new(replica_id.new("client-a"))
  let assert Ok(#(state, _, _, _)) =
    sequence_crdt_kernel.insert(state, 0, json.string("Ada"))
  let assert Ok(#(_, _, operation, _)) = sequence_crdt_kernel.delete(state, 0)
  operation
}

fn sample_sequence_move_operation() -> sequence_crdt_kernel.SequenceCrdtOperation {
  let state = sequence_crdt_kernel.new(replica_id.new("client-a"))
  let assert Ok(#(state, _, _, _)) =
    sequence_crdt_kernel.insert(state, 0, json.string("Ada"))
  let assert Ok(#(state, _, _, _)) =
    sequence_crdt_kernel.insert(state, 1, json.string("Grace"))
  let assert Ok(#(_, _, operation, _)) = sequence_crdt_kernel.move(state, 0, 1)
  operation
}

fn sample_sequence_replace_operation() -> sequence_crdt_kernel.SequenceCrdtOperation {
  let state = sequence_crdt_kernel.new(replica_id.new("client-a"))
  let assert Ok(#(state, _, _, _)) =
    sequence_crdt_kernel.insert(state, 0, json.string("Grace"))
  let assert Ok(#(_, _, operation, _)) =
    sequence_crdt_kernel.replace(state, 0, simple_sequence_value())
  operation
}

fn sample_noncanonical_sequence_insert_operation() -> sequence_crdt_kernel.SequenceCrdtOperation {
  let assert Ok(#(_, _, operation, _)) =
    sequence_crdt_kernel.insert(
      sequence_crdt_kernel.new(replica_id.new("client-a")),
      0,
      noncanonical_nested_sequence_value(),
    )
  operation
}

fn decode_sequence_channel_round_trip(
  operation: sequence_crdt_kernel.SequenceCrdtOperation,
) -> sequence_crdt_kernel.SequenceCrdtOperation {
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/items",
      channel.SequenceCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/items", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(channel.SequenceCrdtOperation(decoded)) =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(
        channel.SequenceCrdtChannel,
      )),
    )
  decoded
}

fn assert_sequence_channel_round_trip(
  operation: sequence_crdt_kernel.SequenceCrdtOperation,
) -> Nil {
  decode_sequence_channel_round_trip(operation) |> expect.to_equal(operation)
}

pub fn sequence_insert_channel_operation_round_trips_test() -> Nil {
  assert_sequence_channel_round_trip(sample_sequence_insert_operation())
}

pub fn sequence_crdt_channel_wire_name_test() -> Nil {
  assert_crdt_channel_wire_name(
    channel.SequenceCrdtChannel,
    "sequenceCrdt",
    "sequence",
  )
}

pub fn sequence_crdt_operation_wire_names_test() -> Nil {
  [
    #(sample_sequence_insert_operation(), "Insert"),
    #(sample_sequence_delete_operation(), "Delete"),
    #(sample_sequence_move_operation(), "Move"),
    #(sample_sequence_replace_operation(), "Replace"),
  ]
  |> list.each(fn(row) {
    let #(operation, suffix) = row
    assert_crdt_operation_wire_name(
      wire_op.encode_sequence_crdt_operation(operation),
      wire_op.sequence_crdt_operation_decoder(),
      operation,
      "sequenceCrdt" <> suffix,
      "sequence" <> suffix,
    )
  })
}

fn assert_crdt_channel_wire_name(
  kind: channel.ChannelType,
  current: String,
  legacy: String,
) -> Nil {
  channel.type_to_string(kind) |> expect.to_equal(current)
  channel.string_to_type(current) |> expect.to_equal(Ok(kind))
  channel.string_to_type(legacy) |> expect.to_equal(Error(Nil))
  channel.fluid_type_to_string(kind)
  |> expect.to_equal("org.watershed/" <> current)
  channel.fluid_string_to_type("org.watershed/" <> current)
  |> expect.to_equal(Ok(kind))
  channel.fluid_string_to_type("org.watershed/" <> legacy)
  |> expect.to_equal(Error(Nil))
}

fn assert_crdt_operation_wire_name(
  payload: json.Json,
  decoder: decode.Decoder(op),
  operation: op,
  current: String,
  legacy: String,
) -> Nil {
  let encoded = json.to_string(payload)
  parse(encoded, decode.at(["type"], decode.string)) |> expect.to_equal(current)
  parse(encoded, decoder) |> expect.to_equal(operation)
  encoded
  |> string.replace("\"" <> current <> "\"", "\"" <> legacy <> "\"")
  |> json.parse(decoder)
  |> expect.to_be_error
  Nil
}

pub fn sequence_delete_channel_operation_round_trips_test() -> Nil {
  assert_sequence_channel_round_trip(sample_sequence_delete_operation())
}

pub fn sequence_move_channel_operation_round_trips_test() -> Nil {
  assert_sequence_channel_round_trip(sample_sequence_move_operation())
}

pub fn sequence_replace_channel_operation_round_trips_test() -> Nil {
  assert_sequence_channel_round_trip(sample_sequence_replace_operation())
}

pub fn sequence_insert_noncanonical_json_semantics_round_trip_test() -> Nil {
  let original = sample_noncanonical_sequence_insert_operation()
  let decoded = decode_sequence_channel_round_trip(original)

  channel.same_shape(
    channel.SequenceCrdtOperation(original),
    channel.SequenceCrdtOperation(decoded),
  )
  |> expect.to_be_true()

  let fresh = fn() { sequence_crdt_kernel.new(replica_id.new("observer")) }
  let #(original_state, _) =
    sequence_crdt_kernel.apply_remote(fresh(), original)
  let #(decoded_state, _) = sequence_crdt_kernel.apply_remote(fresh(), decoded)

  channel.same_snapshot(
    channel.SequenceCrdtSummary(original_state.sequenced),
    channel.SequenceCrdtSummary(decoded_state.sequenced),
  )
  |> expect.to_be_true()
}

pub fn sequence_delta_stays_double_encoded_in_channel_payload_test() -> Nil {
  let operation = sample_sequence_insert_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/items",
      channel.SequenceCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/items", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(delta) =
    decode.run(payload, decode.at(["delta"], decode.string))
  let _ =
    sequence.from_json(delta, wire.json_value_decoder())
    |> expect.to_be_ok()
  Nil
}

pub fn sequence_decoder_rejects_malformed_delta_envelope_test() -> Nil {
  let dynamic =
    parse(
      "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"items\",\"contents\":{\"type\":\"sequenceCrdtDelete\",\"index\":0,\"delta\":\"not-json\"}}}}}",
      decode.dynamic,
    )
  let assert Ok(wire_op.ChannelOperation("watershed/items", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(
        channel.SequenceCrdtChannel,
      )),
    )
    |> expect.to_be_error()
  Nil
}

pub fn sequence_decoder_rejects_compacted_state_as_delta_test() -> Nil {
  let frontier =
    version_vector.new()
    |> version_vector.set_max(replica_id.new("victim"), 1)
  let #(forged_delta, _) =
    sequence.compact(sequence.new(replica_id.new("attacker")), frontier)
  let encoded =
    fluid_container.encode(fluid_container.ChannelOperation(
      fluid_container.Route("watershed", "items"),
      json.object([
        #("type", json.string("sequenceCrdtDelete")),
        #("index", json.int(0)),
        #(
          "delta",
          json.string(
            json.to_string(
              sequence.to_json(forged_delta, fn(value: json.Json) { value }),
            ),
          ),
        ),
      ]),
    ))
    |> expect.to_be_ok
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/items", payload)) =
    wire_op.decode_operation_contents(dynamic)

  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(
        channel.SequenceCrdtChannel,
      )),
    )
    |> expect.to_be_error()
  Nil
}

// New tests for attach operations and the summary blob

pub fn attach_codec_round_trip_test() -> Nil {
  let entries = [#("k", json.int(1)), #("s", json.string("v"))]
  let encoded =
    expect.to_be_ok(wire_op.encode_attach(
      "watershed/root",
      channel.MapSnapshot(entries),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(attach) -> {
      let assert wire_op.AttachOperation(address, snapshot) = attach
      address |> expect.to_equal("watershed/root")
      snapshot |> expect.to_equal(channel.MapSnapshot(entries))
    }
    Error(_) -> panic as "attach decode failed"
  }
}

fn map_attach_fixture(gc: option.Option(json.Json)) -> String {
  let blob = fn(name, value) {
    json.object([
      #("path", json.string(name)),
      #("mode", json.string("100644")),
      #("type", json.string("Blob")),
      #(
        "value",
        json.object([
          #("contents", json.string(json.to_string(value))),
          #("encoding", json.string("utf-8")),
        ]),
      ),
    ])
  }
  let entries = [
    blob(
      "header",
      json.object([
        #("blobs", json.preprocessed_array([])),
        #(
          "content",
          json.object([
            #(
              "k",
              json.object([
                #("type", json.string("Plain")),
                #("value", json.int(4)),
              ]),
            ),
          ]),
        ),
      ]),
    ),
    blob(
      ".attributes",
      json.object([
        #("type", json.string("https://graph.microsoft.com/types/map")),
        #("snapshotFormatVersion", json.string("0.2")),
        #("packageVersion", json.string("3.1.0")),
      ]),
    ),
  ]
  let entries = case gc {
    None -> entries
    Some(value) -> list.append(entries, [blob(".gcdata", value)])
  }
  fluid_container.encode(fluid_container.ChannelAttach(
    fluid_container.Route("A", "child"),
    "https://graph.microsoft.com/types/map",
    json.object([#("entries", json.preprocessed_array(entries))]),
  ))
  |> expect.to_be_ok
  |> json.to_string
}

pub fn map_attach_accepts_legacy_snapshot_without_gc_metadata_test() {
  let encoded = map_attach_fixture(None)
  wire_op.decode_operation_contents(parse(encoded, decode.dynamic))
  |> expect.to_equal(
    Ok(wire_op.AttachOperation(
      "A/child",
      channel.MapSnapshot([#("k", json.int(4))]),
    )),
  )
}

pub fn map_attach_accepts_structural_gc_metadata_test() {
  let gc =
    json.object([
      #(
        "gcNodes",
        json.object([#("/", json.array(["/A/target"], json.string))]),
      ),
    ])
  let encoded = map_attach_fixture(Some(gc))
  wire_op.decode_operation_contents(parse(encoded, decode.dynamic))
  |> expect.to_equal(
    Ok(wire_op.AttachOperation(
      "A/child",
      channel.MapSnapshot([#("k", json.int(4))]),
    )),
  )
}

pub fn map_attach_rejects_malformed_gc_metadata_test() {
  let invalid = [
    json.object([]),
    json.object([#("gcNodes", json.string("invalid"))]),
    json.object([#("gcNodes", json.object([#("/", json.array([4], json.int))]))]),
  ]
  list.each(invalid, fn(gc) {
    let encoded = map_attach_fixture(Some(gc))
    let _ =
      wire_op.decode_operation_contents(parse(encoded, decode.dynamic))
      |> expect.to_be_error
    Nil
  })
}

fn map_attach_outgoing_routes(address: String, values: List(json.Json)) {
  let entries =
    list.index_map(values, fn(value, index) { #(string.inspect(index), value) })
  let assert Ok(fluid_container.ChannelAttach(_, _, snapshot)) =
    wire_op.attachment_message(address, channel.MapSnapshot(entries))
  let assert Ok(entries) =
    json.parse(
      json.to_string(snapshot),
      decode.at(["entries"], decode.list(decode.dynamic)),
    )
  let assert Ok(gc) =
    list.find(entries, fn(entry) {
      decode.run(entry, decode.at(["path"], decode.string)) == Ok(".gcdata")
    })
  let assert Ok(contents) =
    decode.run(gc, decode.at(["value", "contents"], decode.string))
  json.parse(contents, decode.at(["gcNodes", "/"], decode.list(decode.string)))
  |> expect.to_be_ok
}

pub fn map_attach_gc_resolves_relative_routes_in_source_datastore_test() {
  let relative =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("target")),
    ])
  let absolute =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/other")),
    ])
  map_attach_outgoing_routes("A/source", [relative, absolute, relative])
  |> expect.to_equal(["/A/target", "/A/other"])
  map_attach_outgoing_routes("B/source", [relative, absolute, relative])
  |> expect.to_equal(["/B/target", "/A/other"])
}

pub fn map_attach_gc_rejects_unsupported_handle_routes_test() {
  let invalid = [
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/target")),
      #("payloadPending", json.bool(True)),
    ]),
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/../target")),
    ]),
  ]
  list.each(invalid, fn(value) {
    let assert Error(fluid_container.InvalidRoute("SharedMap attach GC", _)) =
      wire_op.attachment_message(
        "A/source",
        channel.MapSnapshot([
          #("link", value),
        ]),
      )
    Nil
  })
}

pub fn decode_operation_contents_discrimination_test() -> Nil {
  // A map envelope decodes as ChannelOperation, its payload left for stage-two
  // decoding against the addressed channel's registered type.
  let map_json =
    "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"root\",\"contents\":{\"type\":\"set\",\"key\":\"k\",\"value\":{\"type\":\"Plain\",\"value\":4}}}}}}"
  let dynamic = parse(map_json, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(contents) -> {
      let assert wire_op.ChannelOperation(address, payload) = contents
      address |> expect.to_equal("watershed/root")
      case
        decode.run(
          payload,
          checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
        )
      {
        Ok(channel.MapOperation(Set(k, _))) -> k |> expect.to_equal("k")
        Ok(_) | Error(_) -> panic as "stage-two map op decode failed"
      }
    }
    Error(_) -> panic as "channel op decode failed"
  }
}

pub fn decode_operation_contents_rejects_bad_attach_test() -> Nil {
  // An explicit "attach" with an unknown channel type must be rejected.
  let bad =
    fluid_container.encode(fluid_container.ChannelAttach(
      fluid_container.Route("watershed", "root"),
      "weird",
      json.object([#("entries", json.preprocessed_array([]))]),
    ))
    |> expect.to_be_ok
    |> json.to_string
  let dynamic = parse(bad, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Error(_) -> Nil
    Ok(_) ->
      panic as "expected bad attach to be rejected, not decoded as channel op"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Counter channels (R2)
// ─────────────────────────────────────────────────────────────────────────────

pub fn counter_attach_codec_round_trip_test() -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_attach(
      "watershed/tally",
      channel.CounterSnapshot(41),
    ))
    |> json.to_string
  string_contains(encoded, "\"type\":\"org.watershed/counter\"")
  |> expect.to_be_true()
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.AttachOperation(address, snapshot)) -> {
      address |> expect.to_equal("watershed/tally")
      snapshot |> expect.to_equal(channel.CounterSnapshot(41))
    }
    Ok(wire_op.ChannelOperation(..)) | Error(_) ->
      panic as "counter attach decode failed"
  }
}

pub fn counter_channel_operation_stage_two_decode_test() -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/tally",
      channel.CounterOperation(counter_kernel.Increment(5)),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.ChannelOperation(address, payload)) -> {
      address |> expect.to_equal("watershed/tally")
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.CounterChannel)),
      )
      |> expect.to_equal(
        Ok(channel.CounterOperation(counter_kernel.Increment(5))),
      )
      // The same payload must not decode against the map grammar.
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
      )
      |> expect.to_be_error()
      Nil
    }
    Ok(wire_op.AttachOperation(..)) | Error(_) ->
      panic as "counter channel op decode failed"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Claims channels (R3)
// ─────────────────────────────────────────────────────────────────────────────

pub fn claim_operation_round_trip_test() -> Nil {
  let operation = claims_kernel.Claim("owner", json.string("alice"), 9)
  let encoded =
    expect.to_be_ok(wire_op.encode_claim_envelope("watershed/locks", operation))
    |> json.to_string
  let decoded = parse(encoded, claim_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/locks", operation))
}

fn claim_envelope_decoder() -> decode.Decoder(
  #(String, claims_kernel.ClaimOperation),
) {
  routed_payload_decoder(wire_op.claim_operation_decoder())
}

fn routed_payload_decoder(
  payload: decode.Decoder(operation),
) -> decode.Decoder(#(String, operation)) {
  use datastore <- decode.then(decode.at(["contents", "address"], decode.string))
  use address <- decode.then(decode.at(
    ["contents", "contents", "content", "address"],
    decode.string,
  ))
  use operation <- decode.then(decode.at(
    ["contents", "contents", "content", "contents"],
    payload,
  ))
  decode.success(#(datastore <> "/" <> address, operation))
}

pub fn claim_channel_operation_stage_two_decode_test() -> Nil {
  let operation = claims_kernel.Claim("owner", json.string("alice"), 9)
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/locks",
      channel.ClaimsOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.ChannelOperation(address, payload)) -> {
      address |> expect.to_equal("watershed/locks")
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.ClaimsChannel)),
      )
      |> expect.to_equal(Ok(channel.ClaimsOperation(operation)))
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
      )
      |> expect.to_be_error()
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.CounterChannel)),
      )
      |> expect.to_be_error()
      Nil
    }
    Ok(wire_op.AttachOperation(..)) | Error(_) ->
      panic as "claim channel op decode failed"
  }
}

pub fn claims_attach_codec_round_trip_test() -> Nil {
  let snapshot = channel.ClaimsSnapshot([#("owner", json.string("alice"), 7)])
  let encoded =
    expect.to_be_ok(wire_op.encode_attach("watershed/locks", snapshot))
    |> json.to_string
  string_contains(encoded, "\"type\":\"org.watershed/claims\"")
  |> expect.to_be_true()
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.AttachOperation(address, decoded)) -> {
      address |> expect.to_equal("watershed/locks")
      decoded |> expect.to_equal(snapshot)
    }
    Ok(wire_op.ChannelOperation(..)) | Error(_) ->
      panic as "claims attach decode failed"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// OR-map channels (OM4)
// ─────────────────────────────────────────────────────────────────────────────

fn sample_tally_operation() -> or_map_kernel.OrMapOperation {
  let state =
    or_map_kernel.new(replica_id.new("client-a"), or_map_kernel.TallyMode)
  let assert Ok(#(_, _, operation, _)) =
    or_map_kernel.increment(state, "score", 4)
  operation
}

fn sample_register_operation() -> or_map_kernel.OrMapOperation {
  let state =
    or_map_kernel.new(replica_id.new("client-a"), or_map_kernel.RegisterMode)
  let assert Ok(#(_, _, operation, _)) =
    or_map_kernel.set_register(state, "name", "Ada", 123)
  operation
}

fn sample_remove_operation() -> or_map_kernel.OrMapOperation {
  let state =
    or_map_kernel.new(replica_id.new("client-a"), or_map_kernel.TallyMode)
  let assert Ok(#(state, _, _, _)) = or_map_kernel.increment(state, "score", 4)
  let assert Ok(#(_, _, operation, _)) = or_map_kernel.remove(state, "score")
  operation
}

fn round_trip_or_map_operation(operation: or_map_kernel.OrMapOperation) -> Nil {
  let encoded =
    expect.to_be_ok(wire_op.encode_or_map_envelope(
      "watershed/scores",
      operation,
    ))
    |> json.to_string
  let decoded = parse(encoded, or_map_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/scores", operation))
}

fn or_map_envelope_decoder() -> decode.Decoder(
  #(String, or_map_kernel.OrMapOperation),
) {
  routed_payload_decoder(wire_op.or_map_operation_decoder())
}

pub fn or_map_increment_operation_round_trip_test() -> Nil {
  round_trip_or_map_operation(sample_tally_operation())
}

pub fn or_map_register_operation_round_trip_test() -> Nil {
  round_trip_or_map_operation(sample_register_operation())
}

fn sample_mv_or_map_operation() -> or_map_kernel.OrMapOperation {
  let assert Ok(#(_, _, operation, _)) =
    or_map_kernel.set_mv_register(
      or_map_kernel.new(replica_id.new("writer"), or_map_kernel.MvRegisterMode),
      "gate",
      "open",
    )
  operation
}

pub fn or_map_mv_register_operation_round_trip_test() -> Nil {
  let operation = sample_mv_or_map_operation()
  round_trip_or_map_operation(operation)
  json.parse(
    wire_op.encode_or_map_operation(operation) |> json.to_string,
    decode.field("type", decode.string, decode.success),
  )
  |> expect.to_equal(Ok("orMapSetMvRegister"))
}

fn mv_or_map_write(key: String, value: json.Json, delta: String) -> String {
  json.object([
    #("type", json.string("orMapSetMvRegister")),
    #("key", json.string(key)),
    #("value", value),
    #("delta", json.string(delta)),
  ])
  |> json.to_string
}

pub fn or_map_mv_register_rejects_mismatched_intent_test() -> Nil {
  let assert or_map_kernel.SetMvRegister(_, _, delta) =
    sample_mv_or_map_operation()
  let encoded = or_map.delta_to_json(delta) |> json.to_string
  let assert or_map_kernel.Increment(_, _, tally_delta) =
    sample_tally_operation()
  [
    mv_or_map_write("gate", json.int(7), encoded),
    mv_or_map_write("other", json.string("open"), encoded),
    mv_or_map_write("gate", json.string("closed"), encoded),
    mv_or_map_write(
      "gate",
      json.string("open"),
      or_map.delta_to_json(tally_delta) |> json.to_string,
    ),
  ]
  |> list.each(fn(raw) {
    json.parse(raw, wire_op.or_map_operation_decoder())
    |> result.is_error
    |> expect.to_be_true()
  })
}

pub fn or_map_mv_register_intent_rejects_hidden_changes_test() -> Nil {
  let assert or_map_kernel.SetMvRegister(_, _, delta) =
    sample_mv_or_map_operation()
  let encoded = or_map.delta_to_json(delta) |> json.to_string
  let assert Ok([entry]) =
    json.parse(
      encoded,
      decode.at(["state", "entries"], decode.list(wire.json_value_decoder())),
    )
  let duplicate =
    string.replace(
      encoded,
      "\"entries\":[",
      "\"entries\":[" <> json.to_string(entry) <> ",",
    )
  duplicate |> expect.to_not_equal(encoded)
  json.parse(
    mv_or_map_write("gate", json.string("open"), duplicate),
    wire_op.or_map_operation_decoder(),
  )
  |> expect.to_be_error()
  let assert Ok(#(other, _, or_map_kernel.SetMvRegister(_, _, hidden))) =
    or_map_kernel.p2p_set_mv_register(
      or_map_kernel.new(replica_id.new("other"), or_map_kernel.MvRegisterMode),
      "hidden",
      "value",
    )
  let assert Ok(#(_, _, or_map_kernel.Remove(_, removed))) =
    or_map_kernel.p2p_remove(other, "hidden")
  list.each([hidden, removed], fn(extra) {
    let assert Ok(forged) = or_map.merge_deltas(delta, extra)
    let forged = or_map.delta_to_json(forged) |> json.to_string
    or_map.delta_from_json(forged) |> expect.to_be_ok()
    json.parse(
      mv_or_map_write("gate", json.string("open"), forged),
      wire_op.or_map_operation_decoder(),
    )
    |> expect.to_be_error()
  })
}

pub fn or_map_mv_register_rejects_corrupt_nested_causal_state_test() -> Nil {
  let assert Ok(#(state, _, or_map_kernel.SetMvRegister(_, _, delta))) =
    or_map_kernel.p2p_set_mv_register(
      or_map_kernel.new(replica_id.new("writer"), or_map_kernel.MvRegisterMode),
      "gate",
      "open",
    )
  let encoded = or_map.delta_to_json(delta) |> json.to_string
  let snapshot =
    or_map.to_json(or_map_kernel.optimistic(state)) |> json.to_string
  json.parse(
    snapshot,
    checked.value(channel.snapshot_decoder(channel.OrMapChannel)),
  )
  |> expect.to_equal(
    Ok(channel.OrMapSnapshot(
      or_map_kernel.MvRegisterMode,
      or_map_kernel.optimistic(state),
    )),
  )
  let assert Ok([change]) =
    json.parse(
      encoded,
      decode.at(
        ["state", "entries"],
        decode.list(decode.field("value", decode.string, decode.success)),
      ),
    )
  let assert Ok(leaf) =
    json.parse(change, decode.at(["state", "payload"], decode.string))
  let assert Ok([snapshot_leaf]) =
    json.parse(
      snapshot,
      decode.at(
        ["state", "entries"],
        decode.list(decode.field("value", decode.string, decode.success)),
      ),
    )
  let entry = "{\"tag\":{\"r\":\"writer\",\"c\":1},\"value\":\"open\"}"
  [
    fn(leaf) { string.replace(leaf, entry, entry <> "," <> entry) },
    fn(leaf) { string.replace(leaf, "\"writer\":1", "\"writer\":-1") },
  ]
  |> list.each(fn(corrupt) {
    let corrupted_leaf = corrupt(leaf)
    corrupted_leaf |> expect.to_not_equal(leaf)
    let corrupt_change =
      string.replace(
        change,
        json.string(leaf) |> json.to_string,
        json.string(corrupted_leaf) |> json.to_string,
      )
    corrupt_change |> expect.to_not_equal(change)
    let corrupt_delta =
      string.replace(
        encoded,
        json.string(change) |> json.to_string,
        json.string(corrupt_change) |> json.to_string,
      )
    corrupt_delta |> expect.to_not_equal(encoded)
    json.parse(
      mv_or_map_write("gate", json.string("open"), corrupt_delta),
      wire_op.or_map_operation_decoder(),
    )
    |> result.is_error
    |> expect.to_be_true()
    let corrupted_leaf = corrupt(snapshot_leaf)
    corrupted_leaf |> expect.to_not_equal(snapshot_leaf)
    let corrupt_snapshot =
      string.replace(
        snapshot,
        json.string(snapshot_leaf) |> json.to_string,
        json.string(corrupted_leaf) |> json.to_string,
      )
    corrupt_snapshot |> expect.to_not_equal(snapshot)
    json.parse(
      corrupt_snapshot,
      checked.value(channel.snapshot_decoder(channel.OrMapChannel)),
    )
    |> result.is_error
    |> expect.to_be_true()
  })
}

pub fn or_map_remove_operation_round_trip_test() -> Nil {
  round_trip_or_map_operation(sample_remove_operation())
}

pub fn or_map_channel_operation_stage_two_decode_test() -> Nil {
  let operation = sample_tally_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/scores",
      channel.OrMapOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.ChannelOperation(address, payload)) -> {
      address |> expect.to_equal("watershed/scores")
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.OrMapChannel)),
      )
      |> expect.to_equal(Ok(channel.OrMapOperation(operation)))
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
      )
      |> expect.to_be_error()
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.CounterChannel)),
      )
      |> expect.to_be_error()
      Nil
    }
    Ok(wire_op.AttachOperation(..)) | Error(_) ->
      panic as "or-map channel op decode failed"
  }
}

pub fn or_map_attach_codec_round_trip_test() -> Nil {
  let state =
    or_map_kernel.new(replica_id.new("client-a"), or_map_kernel.TallyMode)
  let assert Ok(#(state, _, _, _)) = or_map_kernel.increment(state, "score", 4)
  let encoded =
    expect.to_be_ok(wire_op.encode_attach(
      "watershed/scores",
      channel.OrMapSnapshot(
        or_map_kernel.mode(state),
        or_map_kernel.optimistic(state),
      ),
    ))
    |> json.to_string
  string_contains(encoded, "\"type\":\"org.watershed/ormap\"")
  |> expect.to_be_true()
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.AttachOperation(address, channel.OrMapSnapshot(mode, snapshot))) -> {
      address |> expect.to_equal("watershed/scores")
      mode |> expect.to_equal(or_map_kernel.TallyMode)
      let assert Ok(kernel) =
        or_map_kernel.from_sequenced(snapshot, mode, replica_id.new("loader"))
      or_map_kernel.entries(kernel)
      |> expect.to_equal([#("score", or_map_kernel.Tally(4))])
    }
    Ok(wire_op.AttachOperation(..))
    | Ok(wire_op.ChannelOperation(..))
    | Error(_) -> panic as "or-map attach decode failed"
  }
}

pub fn summary_blob_mixed_channel_types_round_trip_test() -> Nil {
  let or_map =
    or_map_kernel.new(replica_id.new("client-a"), or_map_kernel.TallyMode)
  let assert Ok(#(or_map, _, _, _)) =
    or_map_kernel.increment(or_map, "score", 2)
  let document =
    checked.value(
      fluid_document.native(9, 0, [3], [
        #("watershed/root", channel.MapSnapshot([#("k", json.int(1))])),
        #("watershed/tally", channel.CounterSnapshot(7)),
        #(
          "watershed/scores",
          channel.OrMapSnapshot(
            or_map_kernel.mode(or_map),
            or_map_kernel.optimistic(or_map),
          ),
        ),
        #(
          "watershed/locks",
          channel.ClaimsSnapshot([#("owner", json.string("alice"), 9)]),
        ),
      ]),
    )
  let assert Ok(encoded) = fluid_document.encode(document)
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  case fluid_document.decode(encoded, None, session, view) {
    Ok(blob) -> {
      let blob = fluid_document.inspect(blob)
      blob.sequence_number |> expect.to_equal(9)
      let assert [
        root,
        tally,
        summary_blob.ChannelSnapshot(
          address: "watershed/scores",
          snapshot: channel.OrMapSnapshot(mode, snapshot),
        ),
        locks,
      ] = blob.channels
      root
      |> expect.to_equal(summary_blob.ChannelSnapshot(
        address: "watershed/root",
        snapshot: channel.MapSnapshot([#("k", json.int(1))]),
      ))
      tally
      |> expect.to_equal(summary_blob.ChannelSnapshot(
        address: "watershed/tally",
        snapshot: channel.CounterSnapshot(7),
      ))
      mode |> expect.to_equal(or_map_kernel.TallyMode)
      let assert Ok(kernel) =
        or_map_kernel.from_sequenced(snapshot, mode, replica_id.new("loader"))
      or_map_kernel.entries(kernel)
      |> expect.to_equal([#("score", or_map_kernel.Tally(2))])
      locks
      |> expect.to_equal(summary_blob.ChannelSnapshot(
        address: "watershed/locks",
        snapshot: channel.ClaimsSnapshot([
          #("owner", json.string("alice"), 9),
        ]),
      ))
    }

    Error(_) -> panic as "mixed document summary decode failed"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Register collection channels
// ─────────────────────────────────────────────────────────────────────────────

pub fn register_map_channel_wire_name_test() -> Nil {
  let registers = channel.RegisterMapChannel
  channel.type_to_string(registers) |> expect.to_equal("registerMap")
  channel.string_to_type("registerMap") |> expect.to_equal(Ok(registers))
  channel.fluid_type_to_string(registers)
  |> expect.to_equal("org.watershed/registerMap")
  channel.fluid_string_to_type("org.watershed/registerMap")
  |> expect.to_equal(Ok(registers))
  channel.string_to_type("registerCollection") |> expect.to_equal(Error(Nil))
  channel.fluid_string_to_type("org.watershed/registerCollection")
  |> expect.to_equal(Error(Nil))
}

pub fn register_map_operation_wire_name_test() -> Nil {
  let operation = register_map_kernel.Write("station", json.string("A"), 7)
  let current =
    "{\"type\":\"registerMapWrite\",\"key\":\"station\",\"value\":{\"type\":\"Plain\",\"value\":\"A\"},\"refSeq\":7}"
  let legacy =
    "{\"type\":\"registerWrite\",\"key\":\"station\",\"value\":{\"type\":\"Plain\",\"value\":\"A\"},\"refSeq\":7}"
  wire_op.encode_register_map_operation(operation)
  |> json.to_string
  |> expect.to_equal(current)
  let decoder = wire_op.register_map_operation_decoder()
  parse(current, decoder) |> expect.to_equal(operation)
  json.parse(legacy, decoder) |> expect.to_be_error
  Nil
}

pub fn register_map_operation_round_trip_test() -> Nil {
  let operation =
    register_map_kernel.Write(
      "station",
      json.string("A"),
      reference_sequence_number: 7,
    )
  let encoded =
    expect.to_be_ok(wire_op.encode_register_map_envelope(
      "watershed/registers",
      operation,
    ))
    |> json.to_string
  let decoded = parse(encoded, register_map_envelope_decoder())
  decoded |> expect.to_equal(#("watershed/registers", operation))
}

fn register_map_envelope_decoder() -> decode.Decoder(
  #(String, register_map_kernel.WriteOperation),
) {
  routed_payload_decoder(wire_op.register_map_operation_decoder())
}

pub fn register_map_channel_operation_stage_two_decode_test() -> Nil {
  let operation =
    register_map_kernel.Write(
      "station",
      json.string("A"),
      reference_sequence_number: 7,
    )
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/registers",
      channel.RegisterMapOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.ChannelOperation(address, payload)) -> {
      address |> expect.to_equal("watershed/registers")
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(
          channel.RegisterMapChannel,
        )),
      )
      |> expect.to_equal(Ok(channel.RegisterMapOperation(operation)))
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
      )
      |> expect.to_be_error()
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.CounterChannel)),
      )
      |> expect.to_be_error()
      Nil
    }
    Ok(wire_op.AttachOperation(..)) | Error(_) ->
      panic as "register map channel op decode failed"
  }
}

pub fn register_map_snapshot_round_trip_test() -> Nil {
  let version = register_map_kernel.VersionedValue(json.string("A"), 5)
  let snapshot =
    channel.RegisterMapSnapshot([
      #("station", register_map_kernel.Register(version, [version])),
    ])
  let encoded =
    expect.to_be_ok(wire_op.encode_attach("watershed/registers", snapshot))
    |> json.to_string
  string_contains(encoded, "\"type\":\"org.watershed/registerMap\"")
  |> expect.to_be_true()
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.AttachOperation(address, decoded)) -> {
      address |> expect.to_equal("watershed/registers")
      decoded |> expect.to_equal(snapshot)
    }
    Ok(wire_op.ChannelOperation(..)) | Error(_) ->
      panic as "register map attach decode failed"
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// TextCrdt wire codecs

fn sample_text_insert_operation() -> text_crdt_kernel.TextCrdtOperation {
  let assert Ok(#(_, _, Some(text_crdt_kernel.Submission(operation, _)))) =
    text_crdt_kernel.insert(
      text_crdt_kernel.new(replica_id.new("client-a")),
      0,
      "héllo 👩🏽‍🚀 мир",
    )
  operation
}

fn sample_text_delete_range_operation() -> text_crdt_kernel.TextCrdtOperation {
  let state = text_crdt_kernel.new(replica_id.new("client-a"))
  let assert Ok(#(state, _, Some(text_crdt_kernel.Submission(_, _)))) =
    text_crdt_kernel.insert(state, 0, "héllo 👩🏽‍🚀 мир")
  let assert Ok(#(_, _, Some(text_crdt_kernel.Submission(operation, _)))) =
    text_crdt_kernel.delete_range(state, 0, 2)
  operation
}

fn sample_text_replace_range_operation() -> text_crdt_kernel.TextCrdtOperation {
  let state = text_crdt_kernel.new(replica_id.new("client-a"))
  let assert Ok(#(state, _, Some(text_crdt_kernel.Submission(_, _)))) =
    text_crdt_kernel.insert(state, 0, "héllo 👩🏽‍🚀 мир")
  let assert Ok(#(_, _, Some(text_crdt_kernel.Submission(operation, _)))) =
    text_crdt_kernel.replace_range(state, 0, 3, "🎉🎊")
  operation
}

fn sample_text_append_operation() -> text_crdt_kernel.TextCrdtOperation {
  let state = text_crdt_kernel.new(replica_id.new("client-a"))
  let assert Ok(#(state, _, Some(text_crdt_kernel.Submission(_, _)))) =
    text_crdt_kernel.insert(state, 0, "héllo")
  let assert #(_, _, Some(text_crdt_kernel.Submission(operation, _))) =
    text_crdt_kernel.append(state, " 👩🏽‍🚀 мир")
  operation
}

fn decode_text_channel_round_trip(
  operation: text_crdt_kernel.TextCrdtOperation,
) -> text_crdt_kernel.TextCrdtOperation {
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(channel.TextCrdtOperation(decoded)) =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
  decoded
}

fn assert_text_channel_round_trip(
  operation: text_crdt_kernel.TextCrdtOperation,
) -> Nil {
  decode_text_channel_round_trip(operation) |> expect.to_equal(operation)
}

pub fn text_crdt_channel_wire_name_test() -> Nil {
  assert_crdt_channel_wire_name(channel.TextCrdtChannel, "textCrdt", "text")
}

pub fn text_crdt_operation_wire_names_test() -> Nil {
  [
    #(sample_text_insert_operation(), "Insert"),
    #(sample_text_delete_range_operation(), "DeleteRange"),
    #(sample_text_replace_range_operation(), "ReplaceRange"),
    #(sample_text_append_operation(), "Append"),
  ]
  |> list.each(fn(row) {
    let #(operation, suffix) = row
    assert_crdt_operation_wire_name(
      wire_op.encode_text_crdt_operation(operation),
      wire_op.text_crdt_operation_decoder(),
      operation,
      "textCrdt" <> suffix,
      "text" <> suffix,
    )
  })
}

pub fn text_insert_channel_operation_round_trips_test() -> Nil {
  assert_text_channel_round_trip(sample_text_insert_operation())
}

pub fn text_delete_range_channel_operation_round_trips_test() -> Nil {
  assert_text_channel_round_trip(sample_text_delete_range_operation())
}

pub fn text_replace_range_channel_operation_round_trips_test() -> Nil {
  assert_text_channel_round_trip(sample_text_replace_range_operation())
}

pub fn text_append_channel_operation_round_trips_test() -> Nil {
  assert_text_channel_round_trip(sample_text_append_operation())
}

pub fn text_channel_operation_stage_two_decode_test() -> Nil {
  let operation = sample_text_append_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  case wire_op.decode_operation_contents(dynamic) {
    Ok(wire_op.ChannelOperation(address, payload)) -> {
      address |> expect.to_equal("watershed/doc")
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
      )
      |> expect.to_equal(Ok(channel.TextCrdtOperation(operation)))
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
      )
      |> expect.to_be_error()
      decode.run(
        payload,
        checked.value(wire_op.channel_operation_decoder(
          channel.SequenceCrdtChannel,
        )),
      )
      |> expect.to_be_error()
      Nil
    }
    Ok(wire_op.AttachOperation(..)) | Error(_) ->
      panic as "text channel op decode failed"
  }
}

pub fn text_insert_envelope_carries_intent_fields_test() -> Nil {
  let operation = sample_text_insert_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(operation_type) =
    decode.run(payload, decode.at(["type"], decode.string))
  let assert Ok(index) = decode.run(payload, decode.at(["index"], decode.int))
  let assert Ok(value) =
    decode.run(payload, decode.at(["value"], decode.string))
  operation_type |> expect.to_equal("textCrdtInsert")
  index |> expect.to_equal(0)
  value |> expect.to_equal("héllo 👩🏽‍🚀 мир")
}

pub fn text_delete_range_envelope_carries_intent_fields_test() -> Nil {
  let operation = sample_text_delete_range_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(operation_type) =
    decode.run(payload, decode.at(["type"], decode.string))
  let assert Ok(start) = decode.run(payload, decode.at(["start"], decode.int))
  let assert Ok(end) = decode.run(payload, decode.at(["end"], decode.int))
  operation_type |> expect.to_equal("textCrdtDeleteRange")
  start |> expect.to_equal(0)
  end |> expect.to_equal(2)
}

pub fn text_replace_range_envelope_carries_intent_fields_test() -> Nil {
  let operation = sample_text_replace_range_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(operation_type) =
    decode.run(payload, decode.at(["type"], decode.string))
  let assert Ok(start) = decode.run(payload, decode.at(["start"], decode.int))
  let assert Ok(end) = decode.run(payload, decode.at(["end"], decode.int))
  let assert Ok(value) =
    decode.run(payload, decode.at(["value"], decode.string))
  operation_type |> expect.to_equal("textCrdtReplaceRange")
  start |> expect.to_equal(0)
  end |> expect.to_equal(3)
  value |> expect.to_equal("🎉🎊")
}

pub fn text_append_envelope_carries_intent_fields_test() -> Nil {
  let operation = sample_text_append_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(operation_type) =
    decode.run(payload, decode.at(["type"], decode.string))
  let assert Ok(value) =
    decode.run(payload, decode.at(["value"], decode.string))
  operation_type |> expect.to_equal("textCrdtAppend")
  value |> expect.to_equal(" 👩🏽‍🚀 мир")
}

pub fn text_delta_stays_double_encoded_in_channel_payload_test() -> Nil {
  let operation = sample_text_insert_operation()
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc",
      channel.TextCrdtOperation(operation),
    ))
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let assert Ok(delta) =
    decode.run(payload, decode.at(["delta"], decode.string))
  let _ = text.from_json(delta) |> expect.to_be_ok()
  Nil
}

pub fn text_decoder_rejects_malformed_delta_envelope_test() -> Nil {
  let dynamic =
    parse(
      "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"doc\",\"contents\":{\"type\":\"textCrdtDeleteRange\",\"start\":0,\"end\":1,\"delta\":\"not-json\"}}}}}",
      decode.dynamic,
    )
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

pub fn text_decoder_rejects_compacted_state_as_delta_test() -> Nil {
  let frontier =
    version_vector.new()
    |> version_vector.set_max(replica_id.new("victim"), 1)
  let #(forged_delta, _) =
    text.compact(text.new(replica_id.new("attacker")), frontier)
  let encoded =
    fluid_container.encode(fluid_container.ChannelOperation(
      fluid_container.Route("watershed", "doc"),
      json.object([
        #("type", json.string("textCrdtDeleteRange")),
        #("start", json.int(0)),
        #("end", json.int(0)),
        #("delta", json.string(json.to_string(text.to_json(forged_delta)))),
      ]),
    ))
    |> expect.to_be_ok
    |> json.to_string
  let dynamic = parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

pub fn text_decoder_rejects_missing_index_field_test() -> Nil {
  let dynamic =
    parse(
      "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"doc\",\"contents\":{\"type\":\"textCrdtInsert\",\"value\":\"a\",\"delta\":\"\"}}}}}",
      decode.dynamic,
    )
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

pub fn text_decoder_rejects_missing_range_fields_test() -> Nil {
  let dynamic =
    parse(
      "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"doc\",\"contents\":{\"type\":\"textCrdtReplaceRange\",\"start\":0,\"value\":\"a\",\"delta\":\"\"}}}}}",
      decode.dynamic,
    )
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

pub fn text_decoder_rejects_missing_delta_field_test() -> Nil {
  let dynamic =
    parse(
      "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"doc\",\"contents\":{\"type\":\"textCrdtAppend\",\"value\":\"a\"}}}}}",
      decode.dynamic,
    )
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

pub fn text_decoder_rejects_unknown_operation_type_test() -> Nil {
  let dynamic =
    parse(
      "{\"type\":\"component\",\"contents\":{\"address\":\"watershed\",\"contents\":{\"type\":\"op\",\"content\":{\"address\":\"doc\",\"contents\":{\"type\":\"textFrobnicate\",\"delta\":\"\"}}}}}",
      decode.dynamic,
    )
  let assert Ok(wire_op.ChannelOperation("watershed/doc", payload)) =
    wire_op.decode_operation_contents(dynamic)
  let _ =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.TextCrdtChannel)),
    )
    |> expect.to_be_error()
  Nil
}
