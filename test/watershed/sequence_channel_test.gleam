import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lattice_core/replica_id
import lattice_sequence/sequence
import signet/types as token
import spillway/message
import spillway/types
import test_support/expect
import watershed/channel
import watershed/handle
import watershed/map_kernel
import watershed/runtime_core.{type Core}
import watershed/sequence_kernel
import watershed/tree/checked_test as checked
import watershed/wire.{type OutboundOperation}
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

fn decode_attach(operation: OutboundOperation) -> #(String, channel.Snapshot) {
  let assert Ok(dynamic_value) =
    json.parse(json.to_string(operation.contents), decode.dynamic)
  let assert Ok(wire_op.AttachOperation(address, snapshot)) =
    wire_op.decode_operation_contents(dynamic_value)
  #(address, snapshot)
}

pub fn detached_sequence_attaches_then_emits_operations_test() -> Nil {
  let address = "watershed/sequence-1"
  let core =
    bootstrap()
    |> runtime_core.create_detached(address, channel.InitSequence)
    |> expect.to_be_ok

  let assert Ok(#(core, events, outbound)) =
    runtime_core.sequence_insert(core, address, 0, json.string("a"))
  outbound |> expect.to_equal([])
  events
  |> expect.to_equal([
    #(
      address,
      channel.SequenceEvent(sequence_kernel.SequenceChanged([json.string("a")])),
    ),
  ])

  let assert Ok(#(core, _, [child_attach, root_handle_operation])) =
    runtime_core.set(
      core,
      "watershed/root",
      "items",
      handle.encode_handle(address),
    )
  let #(child_address, child_snapshot) = decode_attach(child_attach)
  child_address |> expect.to_equal(address)
  let assert Ok(channel.SequenceState(child_kernel)) =
    channel.from_snapshot(child_snapshot, replica: client_id)
  sequence_kernel.values(child_kernel) |> expect.to_equal([json.string("a")])

  let assert Ok(dynamic_value) =
    json.parse(json.to_string(root_handle_operation.contents), decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/root", contents)) =
    wire_op.decode_operation_contents(dynamic_value)
  let assert Ok(channel.MapOperation(map_kernel.Set("items", value))) =
    decode.run(
      contents,
      checked.value(wire_op.channel_operation_decoder(channel.MapChannel)),
    )
  value |> expect.to_equal(handle.encode_handle(address))

  let assert Ok(#(core, _, [operation])) =
    runtime_core.sequence_replace(core, address, 0, json.string("A"))
  json.to_string(operation.contents)
  |> string.contains("\"type\":\"sequenceReplace\"")
  |> expect.to_be_true()
  runtime_core.sequence_values(core, address)
  |> expect.to_equal([json.string("A")])
  runtime_core.sequence_length(core, address) |> expect.to_equal(1)
}

pub fn sequence_invalid_index_is_explicit_core_error_test() -> Nil {
  let core =
    bootstrap()
    |> runtime_core.create_detached(
      "watershed/sequence-1",
      channel.InitSequence,
    )
    |> expect.to_be_ok

  runtime_core.sequence_delete(core, "watershed/sequence-1", 0)
  |> expect.to_equal(
    Error(runtime_core.SequenceOperationFailed(
      "watershed/sequence-1",
      "delete index 0 invalid for length 0",
    )),
  )
}

pub fn attached_sequence_move_and_delete_emit_operations_test() -> Nil {
  let address = "watershed/sequence-1"
  let core =
    bootstrap()
    |> runtime_core.create_detached(address, channel.InitSequence)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.sequence_insert(core, address, 0, json.string("a"))
  let assert Ok(#(core, _, [])) =
    runtime_core.sequence_insert(core, address, 1, json.string("b"))
  let assert Ok(#(core, _, [])) =
    runtime_core.sequence_insert(core, address, 2, json.string("c"))
  let assert Ok(#(core, _, _)) =
    runtime_core.set(
      core,
      "watershed/root",
      "items",
      handle.encode_handle(address),
    )

  let assert Ok(#(core, _, [move_operation])) =
    runtime_core.sequence_move(core, address, 2, 0)
  json.to_string(move_operation.contents)
  |> string.contains("\"type\":\"sequenceMove\"")
  |> expect.to_be_true()
  runtime_core.sequence_values(core, address)
  |> expect.to_equal([json.string("c"), json.string("a"), json.string("b")])
  runtime_core.sequence_length(core, address) |> expect.to_equal(3)

  let assert Ok(#(core, _, [delete_operation])) =
    runtime_core.sequence_delete(core, address, 1)
  json.to_string(delete_operation.contents)
  |> string.contains("\"type\":\"sequenceDelete\"")
  |> expect.to_be_true()
  runtime_core.sequence_values(core, address)
  |> expect.to_equal([json.string("c"), json.string("b")])
  runtime_core.sequence_length(core, address) |> expect.to_equal(2)
}

pub fn sequence_same_shape_treats_equivalent_numbers_as_equal_test() -> Nil {
  let assert Ok(#(_, _, operation, _)) =
    sequence_kernel.insert(
      sequence_kernel.new(replica_id.new("client-a")),
      0,
      json.float(1.0),
    )
  let assert sequence_kernel.Insert(index, _, delta) = operation
  let echoed = sequence_kernel.Insert(index, json.int(1), delta)

  channel.same_shape(
    channel.SequenceOperation(operation),
    channel.SequenceOperation(echoed),
  )
  |> expect.to_be_true()
}

pub fn sequence_same_shape_rejects_altered_delta_test() -> Nil {
  let assert Ok(#(_, _, operation, _)) =
    sequence_kernel.insert(
      sequence_kernel.new(replica_id.new("client-a")),
      0,
      json.string("Ada"),
    )
  let assert sequence_kernel.Insert(index, value, _) = operation
  let altered =
    sequence_kernel.Insert(
      index,
      value,
      sequence.new(replica_id.new("attacker")),
    )

  channel.same_shape(
    channel.SequenceOperation(operation),
    channel.SequenceOperation(altered),
  )
  |> expect.to_be_false()
}

pub fn attached_sequence_insert_attaches_nested_handle_first_test() -> Nil {
  let address = "watershed/sequence-1"
  let child = "watershed/child-1"
  let nested_handle =
    json.object([
      #(
        "items",
        json.array(
          [json.object([#("handle", handle.encode_handle(child))])],
          fn(value) { value },
        ),
      ),
    ])
  let core =
    bootstrap()
    |> runtime_core.create_detached(address, channel.InitSequence)
    |> expect.to_be_ok
    |> runtime_core.create_detached(child, channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, _)) =
    runtime_core.set(
      core,
      "watershed/root",
      "items",
      handle.encode_handle(address),
    )
  checked.value(runtime_core.summary_channels(core))
  |> list.map(fn(entry) { entry.0 })
  |> expect.to_equal(["watershed/root", address])

  let assert Ok(#(core, _, [child_attach, sequence_operation])) =
    runtime_core.sequence_insert(core, address, 0, nested_handle)
  let #(child_address, _) = decode_attach(child_attach)
  child_address |> expect.to_equal(child)
  json.to_string(sequence_operation.contents)
  |> string.contains("\"type\":\"sequenceInsert\"")
  |> expect.to_be_true()

  let assert Ok(#(_, _, [_])) =
    runtime_core.set(core, child, "ready", json.bool(True))
  Nil
}

pub fn attached_sequence_replace_attaches_nested_handle_first_test() -> Nil {
  let address = "watershed/sequence-1"
  let child = "watershed/child-1"
  let nested_handle =
    json.object([
      #(
        "items",
        json.array(
          [json.object([#("handle", handle.encode_handle(child))])],
          fn(value) { value },
        ),
      ),
    ])
  let core =
    bootstrap()
    |> runtime_core.create_detached(address, channel.InitSequence)
    |> expect.to_be_ok
    |> runtime_core.create_detached(child, channel.InitMap)
    |> expect.to_be_ok
  let assert Ok(#(core, _, [])) =
    runtime_core.sequence_insert(core, address, 0, json.string("old"))
  let assert Ok(#(core, _, _)) =
    runtime_core.set(
      core,
      "watershed/root",
      "items",
      handle.encode_handle(address),
    )
  checked.value(runtime_core.summary_channels(core))
  |> list.map(fn(entry) { entry.0 })
  |> expect.to_equal(["watershed/root", address])

  let assert Ok(#(core, _, [child_attach, sequence_operation])) =
    runtime_core.sequence_replace(core, address, 0, nested_handle)
  let #(child_address, _) = decode_attach(child_attach)
  child_address |> expect.to_equal(child)
  json.to_string(sequence_operation.contents)
  |> string.contains("\"type\":\"sequenceReplace\"")
  |> expect.to_be_true()

  let assert Ok(#(_, _, [_])) =
    runtime_core.set(core, child, "ready", json.bool(True))
  Nil
}

pub fn sequence_edit_errors_preserve_optimistic_state_test() -> Nil {
  let address = "watershed/sequence-1"
  let empty =
    bootstrap()
    |> runtime_core.create_detached(address, channel.InitSequence)
    |> expect.to_be_ok

  runtime_core.sequence_insert(empty, address, 1, json.string("a"))
  |> expect.to_equal(
    Error(runtime_core.SequenceOperationFailed(
      address,
      "insert index 1 outside 0..0",
    )),
  )
  runtime_core.sequence_values(empty, address) |> expect.to_equal([])
  runtime_core.sequence_length(empty, address) |> expect.to_equal(0)

  runtime_core.sequence_delete(empty, address, 0)
  |> expect.to_equal(
    Error(runtime_core.SequenceOperationFailed(
      address,
      "delete index 0 invalid for length 0",
    )),
  )
  runtime_core.sequence_values(empty, address) |> expect.to_equal([])
  runtime_core.sequence_length(empty, address) |> expect.to_equal(0)

  runtime_core.sequence_move(empty, address, 0, 0)
  |> expect.to_equal(
    Error(runtime_core.SequenceOperationFailed(
      address,
      "move source index 0 invalid for length 0",
    )),
  )
  runtime_core.sequence_values(empty, address) |> expect.to_equal([])
  runtime_core.sequence_length(empty, address) |> expect.to_equal(0)

  runtime_core.sequence_replace(empty, address, 0, json.string("A"))
  |> expect.to_equal(
    Error(runtime_core.SequenceOperationFailed(
      address,
      "replace index 0 invalid for length 0",
    )),
  )
  runtime_core.sequence_values(empty, address) |> expect.to_equal([])
  runtime_core.sequence_length(empty, address) |> expect.to_equal(0)

  let assert Ok(#(populated, _, [])) =
    runtime_core.sequence_insert(empty, address, 0, json.string("a"))
  runtime_core.sequence_move(populated, address, 0, 1)
  |> expect.to_equal(
    Error(runtime_core.SequenceOperationFailed(
      address,
      "move destination index 1 outside 0..0",
    )),
  )
  runtime_core.sequence_values(populated, address)
  |> expect.to_equal([json.string("a")])
  runtime_core.sequence_length(populated, address) |> expect.to_equal(1)
}

pub fn sequence_wrong_type_and_unknown_address_errors_test() -> Nil {
  let core = bootstrap()

  runtime_core.sequence_insert(core, "watershed/root", 0, json.string("a"))
  |> expect.to_equal(
    Error(runtime_core.WrongChannelType(
      address: "watershed/root",
      expected: channel.SequenceChannel,
      actual: channel.MapChannel,
    )),
  )
  runtime_core.sequence_insert(core, "watershed/missing", 0, json.string("a"))
  |> expect.to_equal(
    Error(runtime_core.UnknownChannel(
      address: "watershed/missing",
      sequence_number: 1,
    )),
  )
}

pub fn sequence_summary_round_trips_test() -> Nil {
  let assert Ok(#(state, _, operation, _)) =
    sequence_kernel.insert(
      sequence_kernel.new(replica_id.new("a")),
      0,
      json.object([
        #("second", json.int(2)),
        #("first", json.int(1)),
      ]),
    )
  let assert Ok(state) = sequence_kernel.ack_local(state, operation)
  let summary = channel.SequenceSummary(state.sequenced)
  let encoded = checked.value(channel.encode_snapshot(summary))
  let assert Ok(decoded) =
    json.parse(
      json.to_string(encoded),
      checked.value(channel.snapshot_decoder(channel.SequenceChannel)),
    )

  channel.same_snapshot(summary, decoded) |> expect.to_be_true()
}

pub fn sequence_discovers_nested_handles_test() -> Nil {
  let assert Ok(#(state, _, _, _)) =
    sequence_kernel.insert(
      sequence_kernel.new(replica_id.new("a")),
      0,
      json.object([
        #(
          "items",
          json.array(
            [json.object([#("handle", handle.encode_handle("child"))])],
            fn(value) { value },
          ),
        ),
      ]),
    )
  channel.handle_addresses(channel.SequenceState(state))
  |> expect.to_equal(["child"])
}
