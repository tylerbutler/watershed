import gleam/dict
import gleam/dynamic/decode
@target(erlang)
import gleam/erlang/process
@target(javascript)
import gleam/javascript/promise.{type Promise}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
@target(erlang)
import gleam/string
import signet/types as token
import spillway/message
@target(erlang)
import spillway/nack
import spillway/types
import test_support/expect
@target(javascript)
import watershed
import watershed/channel
@target(javascript)
import watershed/fifo_work_queue_kernel
@target(erlang)
import watershed/fluid_ids
@target(javascript)
import watershed/handle
import watershed/json_ot
import watershed/json_ot_kernel
import watershed/map_kernel
@target(erlang)
import watershed/recovery
import watershed/rich_text_ot
import watershed/rich_text_ot/attribute_map
import watershed/rich_text_ot_kernel
@target(javascript)
import watershed/runtime
@target(erlang)
import watershed/runtime_beam
@target(erlang)
import watershed/runtime_core
import watershed/sluice/frame
@target(javascript)
import watershed/sluice_js
@target(erlang)
import watershed/summary_policy
@target(javascript)
import watershed/transport_js
@target(erlang)
import watershed/tree/identifier_fixture
@target(erlang)
import watershed/tree/runtime_fixture
@target(erlang)
import watershed/tree/types as tree_types
import watershed/wire
import watershed/wire/fluid_container
@target(erlang)
import watershed/wire/fluid_document
import watershed/wire/op
@target(erlang)
import watershed/wire/socket

fn issue30_initial_snapshot(rich: Bool) -> channel.Snapshot {
  case rich {
    True -> channel.RichTextOtSnapshot(rich_text_ot.empty_document())
    False -> channel.JsonOtSnapshot(json_ot.VArray([]))
  }
}

fn issue30_wire(
  rich: Bool,
  reference: Int,
  position: Int,
  text: String,
) -> channel.ChannelOperation {
  case rich {
    True -> {
      let delta = rich_text_ot.empty_delta()
      let delta = case position {
        0 -> delta
        _ ->
          rich_text_ot.delta_retain(delta, position, attribute_map.empty())
          |> expect.to_be_ok()
      }
      channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
        reference,
        rich_text_ot.delta_insert_text(delta, text, attribute_map.empty())
          |> expect.to_be_ok(),
      ))
    }
    False ->
      channel.JsonOtOperation(
        json_ot_kernel.JsonOtWireOperation(reference, [
          json_ot.list_insert([json_ot.Index(position)], json_ot.VString(text)),
        ]),
      )
  }
}

fn issue30_attach(rich: Bool) -> frame.Sequenced {
  issue32_json_message(
    "peer",
    1,
    wire.OutboundOperation(
      1,
      0,
      "op",
      op.encode_attach("watershed/J", issue30_initial_snapshot(rich))
        |> expect.to_be_ok(),
      None,
    ),
  )
}

fn issue30_remote(rich: Bool) -> frame.Sequenced {
  let message =
    issue32_json_message(
      "peer",
      2,
      op.outbound_channel_operation(
        "watershed/J",
        2,
        1,
        issue30_wire(rich, 1, 0, "R"),
      )
        |> expect.to_be_ok(),
    )
  frame.Sequenced(..message, minimum_sequence_number: 2)
}

fn issue30_assert_submission(
  payload: json.Json,
  rich: Bool,
  reference: Int,
  position: Int,
) -> Nil {
  let parsed =
    json.parse(json.to_string(payload), decode.dynamic) |> expect.to_be_ok()
  let submission = frame.decode_submit_operation(parsed) |> expect.to_be_ok()
  let assert [[outbound]] = submission.batches
  outbound.reference_sequence_number |> expect.to_equal(reference)
  let batch =
    fluid_container.decode(outbound.contents, outbound.metadata)
    |> expect.to_be_ok()
  let message =
    list.find(batch.messages, fn(message) {
      case message.kind {
        fluid_container.ChannelOperation(
          fluid_container.Route("watershed", "J"),
          _,
        ) -> True
        _ -> False
      }
    })
    |> expect.to_be_ok()
  let assert fluid_container.ChannelOperation(_, contents) = message.kind
  let expected = case issue30_wire(rich, reference, position, "L") {
    channel.JsonOtOperation(wire) -> op.encode_json_ot_operation(wire)
    channel.RichTextOtOperation(wire) -> op.encode_rich_text_ot_operation(wire)
    _ -> panic as "expected OT wire"
  }
  wire.json_semantically_equal(contents, expected) |> expect.to_be_true()
}

@target(javascript)
fn issue30_live_queued_js(rich: Bool) -> Nil {
  let reference = transport_js.new_cell(None)
  let sent = transport_js.new_cell([])
  let scheduled = transport_js.new_cell([])
  let owner =
    runtime.start_with_transport(
      http_base_url: "https://unused.invalid",
      connect_message: summary_connect_message(),
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(event, payload) {
            case event {
              "submitOp" ->
                transport_js.set_cell(
                  sent,
                  list.append(transport_js.get_cell(sent), [payload]),
                )
              _ -> Nil
            }
          },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(outcome) { outcome |> expect.to_be_ok() },
    )
  runtime.set_scheduler(
    owner,
    transport_js.Scheduler(
      now_milliseconds: fn() { 0 },
      schedule: fn(action, _) {
        transport_js.set_cell(
          scheduled,
          list.append(transport_js.get_cell(scheduled), [action]),
        )
        fn() { Nil }
      },
    ),
  )
  let assert Some(callbacks) = transport_js.get_cell(reference)
  callbacks.on_event(
    "connect_document_success",
    summary_connected("local", 0) |> json.to_string(),
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([issue30_attach(rich)]) |> json.to_string(),
  )
  let counter = runtime.create_counter(owner) |> expect.to_be_ok()
  runtime.set_checked(
    owner,
    "watershed/root",
    "counter",
    handle.encode_handle(counter),
  )
  |> expect.to_be_ok()
  case issue30_wire(rich, 1, 0, "L") {
    channel.JsonOtOperation(wire) ->
      runtime.submit_json_ot(owner, "watershed/J", wire.components)
    channel.RichTextOtOperation(wire) ->
      runtime.submit_rich_text_ot(owner, "watershed/J", wire.delta)
    _ -> Nil
  }
  callbacks.on_event(
    "op",
    frame.encode_operation_event([issue30_remote(rich)]) |> json.to_string(),
  )
  list.each(transport_js.get_cell(scheduled), fn(action) { action() })
  callbacks.on_close()
  callbacks.on_join()
  callbacks.on_event(
    "connect_document_success",
    summary_connected("new", 2) |> json.to_string(),
  )
  list.each(transport_js.get_cell(scheduled), fn(action) { action() })
  let submissions = transport_js.get_cell(sent)
  runtime.close(owner)
  let assert [first, resent] = submissions
  issue30_assert_submission(first, rich, 1, 0)
  issue30_assert_submission(resent, rich, 2, 1)
}

@target(javascript)
pub fn issue30_live_json_queued_js_test() -> Nil {
  issue30_live_queued_js(False)
}

@target(javascript)
pub fn issue30_live_rich_queued_js_test() -> Nil {
  issue30_live_queued_js(True)
}

@target(erlang)
fn issue30_live_reconnect_beam(rich: Bool) -> Nil {
  let #(owner, handlers, connections, submissions) = summary_actor(0)
  handlers.on_event("op", frame.encode_operation_event([issue30_attach(rich)]))
  case issue30_wire(rich, 1, 0, "L") {
    channel.JsonOtOperation(wire) ->
      process.send(
        owner,
        runtime_beam.SubmitJsonOt("watershed/J", wire.components),
      )
    channel.RichTextOtOperation(wire) ->
      process.send(
        owner,
        runtime_beam.SubmitRichTextOt("watershed/J", wire.delta),
      )
    _ -> Nil
  }
  process.receive(submissions, 1000) |> expect.to_be_ok()
  handlers.on_event("op", frame.encode_operation_event([issue30_remote(rich)]))
  let _ = runtime_beam.connection_observation(owner)
  handlers.on_close("reconnect")
  let current = process.receive(connections, 1000) |> expect.to_be_ok()
  current.on_ready(
    runtime_beam.TransportHandle(
      push: fn(event, payload) {
        case event {
          "submitOp" -> process.send(submissions, payload)
          _ -> Nil
        }
        Ok(Nil)
      },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  current.on_event("connect_document_success", summary_connected("new", 2))
  runtime_beam.await_ready(owner) |> expect.to_be_ok()
  let payload = process.receive(submissions, 1000)
  process.send(owner, runtime_beam.Shutdown)
  issue30_assert_submission(payload |> expect.to_be_ok(), rich, 2, 1)
}

@target(erlang)
pub fn issue30_live_json_reconnect_beam_test() -> Nil {
  issue30_live_reconnect_beam(False)
}

@target(erlang)
pub fn issue30_live_rich_reconnect_beam_test() -> Nil {
  issue30_live_reconnect_beam(True)
}

fn issue30_unavailable_reference(rich: Bool) -> frame.Sequenced {
  let message =
    issue32_json_message(
      "peer",
      3,
      op.outbound_channel_operation(
        "watershed/J",
        3,
        1,
        issue30_wire(rich, 1, 0, "invalid"),
      )
        |> expect.to_be_ok(),
    )
  frame.Sequenced(..message, minimum_sequence_number: 2)
}

@target(javascript)
fn issue30_window_suspension_js(rich: Bool) -> Nil {
  let reference = transport_js.new_cell(None)
  let closes = transport_js.new_cell(0)
  let owner =
    runtime.start_with_transport(
      http_base_url: "https://unused.invalid",
      connect_message: summary_connect_message(),
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(_, _) { Nil },
          close: fn() {
            transport_js.set_cell(closes, transport_js.get_cell(closes) + 1)
          },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(outcome) { outcome |> expect.to_be_ok() },
    )
  let assert Some(callbacks) = transport_js.get_cell(reference)
  callbacks.on_event(
    "connect_document_success",
    summary_connected("local", 0) |> json.to_string(),
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      issue30_attach(rich),
      issue30_remote(rich),
    ])
      |> json.to_string(),
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      issue30_unavailable_reference(rich),
    ])
      |> json.to_string(),
  )
  let phase = runtime.connection_observation(owner).phase
  let retained = case rich {
    True ->
      runtime.rich_text_ot_view(owner, "watershed/J")
      == Ok(
        rich_text_ot.parse_document("[{\"insert\":\"R\"}]") |> expect.to_be_ok(),
      )
    False ->
      runtime.json_ot_view(owner, "watershed/J")
      == Ok(json_ot.VArray([json_ot.VString("R")]))
  }
  let closed = transport_js.get_cell(closes)
  runtime.close(owner)
  phase |> expect.to_equal("suspended")
  retained |> expect.to_be_true()
  closed |> expect.to_equal(1)
}

@target(javascript)
pub fn issue30_json_unavailable_window_suspends_js_test() -> Nil {
  issue30_window_suspension_js(False)
}

@target(javascript)
pub fn issue30_rich_unavailable_window_suspends_js_test() -> Nil {
  issue30_window_suspension_js(True)
}

@target(erlang)
fn issue30_window_suspension_beam(rich: Bool) -> Nil {
  let reference = process.new_subject()
  let closes = process.new_subject()
  let owner =
    runtime_beam.start_with_transport(
      host: "unused.invalid",
      port: 0,
      connect_message: summary_connect_message(),
      transport: runtime_beam.Transport(connect: fn(callbacks) {
        process.send(reference, callbacks)
      }),
    )
    |> expect.to_be_ok()
  let callbacks = process.receive(reference, 1000) |> expect.to_be_ok()
  callbacks.on_ready(
    runtime_beam.TransportHandle(
      push: fn(_, _) { Ok(Nil) },
      close: fn() { process.send(closes, Nil) },
      drop: fn() { Nil },
    ),
  )
  callbacks.on_event("connect_document_success", summary_connected("local", 0))
  runtime_beam.await_ready(owner) |> expect.to_be_ok()
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      issue30_attach(rich),
      issue30_remote(rich),
    ]),
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      issue30_unavailable_reference(rich),
    ]),
  )
  let phase = runtime_beam.connection_observation(owner).phase
  let retained = case rich {
    True ->
      process.call(owner, 1000, runtime_beam.GetRichTextOtView("watershed/J", _))
      == Ok(
        rich_text_ot.parse_document("[{\"insert\":\"R\"}]") |> expect.to_be_ok(),
      )
    False ->
      process.call(owner, 1000, runtime_beam.GetJsonOtView("watershed/J", _))
      == Ok(json_ot.VArray([json_ot.VString("R")]))
  }
  let closed = process.receive(closes, 0)
  process.send(owner, runtime_beam.Shutdown)
  phase |> expect.to_equal("suspended")
  retained |> expect.to_be_true()
  closed |> expect.to_equal(Ok(Nil))
}

@target(erlang)
pub fn issue30_json_unavailable_window_suspends_beam_test() -> Nil {
  issue30_window_suspension_beam(False)
}

@target(erlang)
pub fn issue30_rich_unavailable_window_suspends_beam_test() -> Nil {
  issue30_window_suspension_beam(True)
}

fn issue32_json_message(
  client: String,
  sequence: Int,
  outbound: wire.OutboundOperation,
) -> frame.Sequenced {
  frame.Sequenced(
    client_id: Some(client),
    sequence_number: sequence,
    minimum_sequence_number: 0,
    client_sequence_number: outbound.client_sequence_number,
    reference_sequence_number: outbound.reference_sequence_number,
    operation_type: outbound.operation_type,
    contents: outbound.contents,
    metadata: outbound.metadata,
    timestamp: 0,
    data: None,
    compression: None,
  )
}

fn issue32_json_attach() -> frame.Sequenced {
  let contents =
    op.encode_attach(
      "watershed/J",
      channel.JsonOtSnapshot(
        json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(7)))]),
      ),
    )
    |> expect.to_be_ok()
  issue32_json_message(
    "peer",
    1,
    wire.OutboundOperation(1, 0, "op", contents, None),
  )
}

fn issue32_json_na(client: String, csn: Int) -> frame.Sequenced {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([json_ot.Key("n")], json_ot.VNull),
      object_insert: None,
      na: Some(json_ot.NInt(0)),
    )
  let outbound =
    op.outbound_channel_operation(
      address: "watershed/J",
      client_sequence_number: csn,
      reference_sequence_number: 1,
      operation: channel.JsonOtOperation(
        json_ot_kernel.JsonOtWireOperation(1, [component]),
      ),
    )
    |> expect.to_be_ok()
  issue32_json_message(client, 2, outbound)
}

fn issue32_json_replace(before: Int, after: Int) -> json_ot.Operation {
  [
    json_ot.object_replace(
      [json_ot.Key("n")],
      json_ot.VNumber(json_ot.NInt(before)),
      json_ot.VNumber(json_ot.NInt(after)),
    ),
  ]
}

fn issue32_submitted_csn(sent: List(#(String, json.Json))) -> Int {
  let assert [#("submitOp", payload), ..] =
    list.filter(sent, fn(item) { item.0 == "submitOp" })
  let raw =
    json.parse(json.to_string(payload), decode.dynamic) |> expect.to_be_ok()
  let submission = frame.decode_submit_operation(raw) |> expect.to_be_ok()
  let assert [[operation], ..] = submission.batches
  operation.client_sequence_number
}

@target(javascript)
fn issue32_live_js(own: Bool, check_session_loss: Bool) -> Nil {
  let reference = transport_js.new_cell(None)
  let sent = transport_js.new_cell([])
  let closes = transport_js.new_cell(0)
  let owner =
    runtime.start_with_transport(
      http_base_url: "https://unused.invalid",
      connect_message: summary_connect_message(),
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(event, payload) {
            transport_js.set_cell(sent, [
              #(event, payload),
              ..transport_js.get_cell(sent)
            ])
          },
          close: fn() {
            transport_js.set_cell(closes, transport_js.get_cell(closes) + 1)
          },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(outcome) { outcome |> expect.to_be_ok },
    )
  let assert Some(callbacks) = transport_js.get_cell(reference)
  callbacks.on_event(
    "connect_document_success",
    summary_connected("local", 0) |> json.to_string,
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([issue32_json_attach()]) |> json.to_string,
  )
  runtime.diagnostics(owner).phase |> expect.to_equal("ready")
  runtime.json_ot_view(owner, "watershed/J")
  |> expect.to_equal(
    Ok(json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(7)))])),
  )
  let expected = case own {
    True -> {
      runtime.submit_json_ot(owner, "watershed/J", issue32_json_replace(7, 8))
      json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(8)))])
    }
    False -> json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(7)))])
  }
  let before = transport_js.get_cell(sent)
  let csn = case own {
    True -> issue32_submitted_csn(before)
    False -> 1
  }
  let session_losses = transport_js.new_cell([])
  let _ =
    runtime.subscribe_presence(owner, fn(event) {
      case event {
        runtime.PresenceSessionLost -> {
          transport_js.set_cell(session_losses, [
            #(
              runtime.connection_observation(owner).phase,
              runtime.json_ot_view(owner, "watershed/J"),
            ),
            ..transport_js.get_cell(session_losses)
          ])
          runtime.submit_json_ot(
            owner,
            "watershed/J",
            issue32_json_replace(
              case own {
                True -> 8
                False -> 7
              },
              9,
            ),
          )
          callbacks.on_close()
          callbacks.on_join()
        }
        _ -> Nil
      }
    })
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      issue32_json_na(
        case own {
          True -> "local"
          False -> "peer"
        },
        csn,
      ),
    ])
      |> json.to_string,
  )
  let closed = transport_js.get_cell(closes)
  let retained = runtime.json_ot_view(owner, "watershed/J")
  runtime.submit_json_ot(
    owner,
    "watershed/J",
    issue32_json_replace(
      case own {
        True -> 8
        False -> 7
      },
      9,
    ),
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([noop(3)]) |> json.to_string,
  )
  callbacks.on_close()
  callbacks.on_join()
  let after = transport_js.get_cell(sent)
  runtime.close(owner)
  closed |> expect.to_equal(1)
  retained |> expect.to_equal(Ok(expected))
  after |> expect.to_equal(before)
  case check_session_loss {
    True ->
      transport_js.get_cell(session_losses)
      |> expect.to_equal([#("suspended", Ok(expected))])
    False -> Nil
  }
}

@target(javascript)
pub fn issue32_fix1_live_remote_na_closes_js_transport_test() -> Nil {
  issue32_live_js(False, False)
}

@target(javascript)
pub fn issue32_fix1_live_own_echo_na_closes_js_transport_test() -> Nil {
  issue32_live_js(True, False)
}

@target(javascript)
pub fn issue32_fix2_remote_na_notifies_session_loss_once_after_terminal_install_test() -> Nil {
  issue32_live_js(False, True)
}

@target(javascript)
pub fn issue32_fix2_own_echo_na_notifies_session_loss_once_after_terminal_install_test() -> Nil {
  issue32_live_js(True, True)
}

@target(erlang)
fn issue32_drain_sends(
  sent: process.Subject(#(String, json.Json)),
) -> List(#(String, json.Json)) {
  case process.receive(sent, 0) {
    Ok(item) -> [item, ..issue32_drain_sends(sent)]
    Error(_) -> []
  }
}

@target(erlang)
fn issue32_live_beam(own: Bool) -> Nil {
  let reference = process.new_subject()
  let sent = process.new_subject()
  let closes = process.new_subject()
  let assert Ok(owner) =
    runtime_beam.start_with_transport(
      host: "unused.invalid",
      port: 0,
      connect_message: summary_connect_message(),
      transport: runtime_beam.Transport(connect: fn(callbacks) {
        process.send(reference, callbacks)
      }),
    )
  let callbacks = process.receive(reference, 1000) |> expect.to_be_ok()
  callbacks.on_ready(
    runtime_beam.TransportHandle(
      push: fn(event, payload) {
        process.send(sent, #(event, payload))
        Ok(Nil)
      },
      close: fn() { process.send(closes, Nil) },
      drop: fn() { Nil },
    ),
  )
  callbacks.on_event("connect_document_success", summary_connected("local", 0))
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  callbacks.on_event(
    "op",
    frame.encode_operation_event([issue32_json_attach()]),
  )
  let expected = case own {
    True -> {
      process.send(
        owner,
        runtime_beam.SubmitJsonOt("watershed/J", issue32_json_replace(7, 8)),
      )
      json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(8)))])
    }
    False -> json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(7)))])
  }
  let before =
    process.call(owner, waiting: 1000, sending: runtime_beam.GetJsonOtView(
      "watershed/J",
      _,
    ))
  before |> expect.to_equal(Ok(expected))
  let initial_sends = issue32_drain_sends(sent)
  let csn = case own {
    True -> issue32_submitted_csn(list.reverse(initial_sends))
    False -> 1
  }
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      issue32_json_na(
        case own {
          True -> "local"
          False -> "peer"
        },
        csn,
      ),
    ]),
  )
  let retained =
    process.call(owner, waiting: 1000, sending: runtime_beam.GetJsonOtView(
      "watershed/J",
      _,
    ))
  let closed = process.receive(closes, 0)
  process.send(
    owner,
    runtime_beam.SubmitJsonOt(
      "watershed/J",
      issue32_json_replace(
        case own {
          True -> 8
          False -> 7
        },
        9,
      ),
    ),
  )
  callbacks.on_event("op", frame.encode_operation_event([noop(3)]))
  callbacks.on_close("closed")
  let _ = runtime_beam.connection_observation(owner)
  let after = process.receive(sent, 0)
  process.send(owner, runtime_beam.Shutdown)
  { initial_sends != [] } |> expect.to_be_true()
  closed |> expect.to_equal(Ok(Nil))
  retained |> expect.to_equal(Ok(expected))
  after |> expect.to_be_error()
}

@target(erlang)
pub fn issue32_fix1_live_remote_na_closes_beam_transport_test() -> Nil {
  issue32_live_beam(False)
}

@target(erlang)
pub fn issue32_fix1_live_own_echo_na_closes_beam_transport_test() -> Nil {
  issue32_live_beam(True)
}

@target(javascript)
pub fn inline_join_uses_the_installed_transport_test() -> Nil {
  let pushes = transport_js.new_cell([])
  let document =
    watershed.connect_via(
      tenant: "default",
      document: "inline",
      user_id: "a",
      transport: runtime.Transport(connect: fn(callbacks) {
        callbacks.on_join()
        runtime.TransportHandle(
          push: fn(event, _) {
            transport_js.set_cell(pushes, [
              event,
              ..transport_js.get_cell(pushes)
            ])
          },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(_) { Nil },
    )
  transport_js.get_cell(pushes) |> expect.to_equal(["connect_document"])
  watershed.close(document)
}

@target(javascript)
fn connected(checkpoint: Int) -> String {
  frame.encode_connected(
    client_id: "a",
    tenant_id: "default",
    document_id: "inline",
    scopes: ["doc:read", "doc:write"],
    checkpoint_sequence_number: checkpoint,
    initial_clients: ["a"],
    initial_messages: [],
    timestamp: 0,
    presence_v1: True,
  )
  |> json.to_string
}

fn noop(sequence: Int) -> frame.Sequenced {
  frame.Sequenced(
    client_id: None,
    sequence_number: sequence,
    minimum_sequence_number: 0,
    client_sequence_number: -1,
    reference_sequence_number: 0,
    operation_type: "noop",
    contents: json.null(),
    metadata: None,
    timestamp: 0,
    data: None,
    compression: None,
  )
}

@target(javascript)
pub fn inline_handshake_and_reconnect_catchup_preserve_responses_test() -> Nil {
  let pushes = transport_js.new_cell([])
  let reference = transport_js.new_cell(None)
  let checkpoint = transport_js.new_cell(0)
  let ready = transport_js.new_cell([])
  let document =
    watershed.connect_via(
      tenant: "default",
      document: "inline",
      user_id: "a",
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        callbacks.on_join()
        runtime.TransportHandle(
          push: fn(event, _) {
            transport_js.set_cell(pushes, [
              event,
              ..transport_js.get_cell(pushes)
            ])
            case event {
              "connect_document" ->
                callbacks.on_event(
                  "connect_document_success",
                  connected(transport_js.get_cell(checkpoint)),
                )
              "requestOps" ->
                callbacks.on_event(
                  "op",
                  frame.encode_operation_event([noop(1), noop(2)])
                    |> json.to_string,
                )
              _ -> Nil
            }
          },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(outcome) {
        transport_js.set_cell(ready, [outcome, ..transport_js.get_cell(ready)])
      },
    )
  transport_js.get_cell(ready) |> expect.to_equal([Ok(Nil)])
  let assert Some(callbacks) = transport_js.get_cell(reference)
  callbacks.on_close()
  transport_js.set_cell(checkpoint, 2)
  callbacks.on_join()
  runtime.diagnostics(watershed.runtime_of(document)).last_seen_sequence_number
  |> expect.to_equal(Some(2))
  runtime.diagnostics(watershed.runtime_of(document)).phase
  |> expect.to_equal("ready")
  transport_js.get_cell(pushes)
  |> list.reverse
  |> expect.to_equal(["connect_document", "connect_document", "requestOps"])
  transport_js.get_cell(ready) |> expect.to_equal([Ok(Nil)])
  watershed.close(document)
}

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "withReporter")
fn with_reporter(
  fallback: Bool,
  work: fn(fn() -> Int, fn() -> String) -> Nil,
) -> Nil

@target(javascript)
fn manual_runtime(
  on_ready: fn(Result(Nil, String)) -> Nil,
) -> #(
  runtime.Runtime,
  runtime.TransportCallbacks,
  transport_js.Cell(List(String)),
) {
  let reference = transport_js.new_cell(None)
  let pushes = transport_js.new_cell([])
  let document =
    watershed.connect_via(
      tenant: "default",
      document: "inline",
      user_id: "a",
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(event, _) {
            transport_js.set_cell(pushes, [
              event,
              ..transport_js.get_cell(pushes)
            ])
          },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: on_ready,
    )
  let assert Some(callbacks) = transport_js.get_cell(reference)
  #(watershed.runtime_of(document), callbacks, pushes)
}

@target(javascript)
pub fn a_throwing_subscriber_cannot_skip_other_observers_or_gap_requests_test() -> Nil {
  use count, _ <- with_reporter(False)
  let #(owner, callbacks, pushes) = manual_runtime(fn(_) { Nil })
  callbacks.on_event("connect_document_success", connected(0))
  let seen = transport_js.new_cell([])
  let _good =
    runtime.subscribe(owner, "watershed/root", fn(_) {
      transport_js.set_cell(seen, [
        runtime.get(owner, "watershed/root", "value"),
        ..transport_js.get_cell(seen)
      ])
    })
  let _bad =
    runtime.subscribe(owner, "watershed/root", fn(_) {
      panic as "subscriber fault"
    })
  let first =
    frame.Sequenced(
      ..noop(1),
      client_id: Some("other"),
      operation_type: "op",
      contents: op.encode_map_envelope(
          "watershed/root",
          map_kernel.Set("value", json.int(1)),
        )
        |> expect.to_be_ok,
    )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([first, noop(3)]) |> json.to_string,
  )
  transport_js.get_cell(seen) |> expect.to_equal([Ok(json.int(1))])
  transport_js.get_cell(pushes) |> expect.to_equal(["requestOps"])
  count() |> expect.to_equal(1)
  callbacks.on_event(
    "op",
    frame.encode_operation_event([noop(2)]) |> json.to_string,
  )
  runtime.diagnostics(owner).last_seen_sequence_number
  |> expect.to_equal(Some(3))
  runtime.close(owner)
}

@target(javascript)
pub fn throwing_ready_presence_and_ripple_observers_do_not_stop_the_session_test() -> Nil {
  use count, _ <- with_reporter(False)
  let #(owner, callbacks, _) = manual_runtime(fn(_) { panic as "ready fault" })
  let presence = transport_js.new_cell([])
  let ripples = transport_js.new_cell([])
  runtime.subscribe_presence(owner, fn(frame) {
    transport_js.set_cell(presence, [frame, ..transport_js.get_cell(presence)])
  })
  runtime.subscribe_presence(owner, fn(_) { panic as "presence fault" })
  runtime.subscribe_ripples(owner, fn(_) {
    transport_js.set_cell(ripples, ["received"])
  })
  runtime.subscribe_ripples(owner, fn(_) { panic as "ripple fault" })
  callbacks.on_event("connect_document_success", connected(0))
  transport_js.get_cell(presence)
  |> expect.to_equal([runtime.PresenceSession("a", True)])
  callbacks.on_event(
    "signal",
    frame.encode_signal("other", json.string("hello")) |> json.to_string,
  )
  transport_js.get_cell(ripples) |> expect.to_equal(["received"])
  callbacks.on_event("connect_document_success", connected(0))
  count() |> expect.to_equal(3)
  runtime.diagnostics(owner).phase |> expect.to_equal("ready")
  runtime.close(owner)
}

@target(javascript)
pub fn issue44_presence_replay_reports_errors_without_overwriting_reentrant_state_test() -> Nil {
  use count, _ <- with_reporter(False)
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  callbacks.on_event("connect_document_success", connected(0))
  let token =
    runtime.subscribe_presence(owner, fn(_) {
      runtime.close(owner)
      panic as "replay fault"
    })
  runtime.diagnostics(owner).phase |> expect.to_equal("failed: runtime closed")
  count() |> expect.to_equal(2)
  runtime.unsubscribe(token)
  runtime.unsubscribe(token)
}

@target(javascript)
pub fn issue44_presence_replays_only_ready_sessions_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  let seen = transport_js.new_cell([])
  let before =
    runtime.subscribe_presence(owner, fn(event) {
      transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
    })
  transport_js.get_cell(seen) |> expect.to_equal([])
  callbacks.on_event("connect_document_success", connected(0))
  runtime.unsubscribe(before)
  transport_js.set_cell(seen, [])
  callbacks.on_close()
  let token =
    runtime.subscribe_presence(owner, fn(event) {
      transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
    })
  transport_js.get_cell(seen) |> expect.to_equal([])
  callbacks.on_event("presence_state", "{}")
  transport_js.get_cell(seen) |> expect.to_equal([])
  callbacks.on_join()
  callbacks.on_event("connect_document_success", connected(0))
  transport_js.get_cell(seen)
  |> expect.to_equal([runtime.PresenceSession("a", True)])
  runtime.unsubscribe(token)
  runtime.close(owner)
}

@target(javascript)
pub fn issue44_presence_cancellation_during_dispatch_and_reconnect_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  let seen = transport_js.new_cell([])
  let victim =
    runtime.subscribe_presence(owner, fn(event) {
      transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
    })
  let canceller =
    runtime.subscribe_presence(owner, fn(_) {
      runtime.unsubscribe(victim)
      runtime.unsubscribe(victim)
    })
  callbacks.on_event("connect_document_success", connected(0))
  callbacks.on_close()
  callbacks.on_join()
  callbacks.on_event("connect_document_success", connected(0))
  transport_js.get_cell(seen) |> expect.to_equal([])
  runtime.unsubscribe(canceller)
  runtime.close(owner)
}

@target(javascript)
pub fn issue44_presence_dispatch_retires_an_old_session_after_reentrant_reconnect_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  let seen = transport_js.new_cell([])
  let observer =
    runtime.subscribe_presence(owner, fn(event) {
      transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
    })
  let reconnecting =
    runtime.subscribe_presence(owner, fn(event) {
      case event {
        runtime.PresenceSession("a", _) -> {
          callbacks.on_close()
          callbacks.on_join()
          callbacks.on_event(
            "connect_document_success",
            summary_connected("new", 0) |> json.to_string,
          )
        }
        _ -> Nil
      }
    })
  callbacks.on_event("connect_document_success", connected(0))
  transport_js.get_cell(seen)
  |> expect.to_equal([
    runtime.PresenceSession("new", False),
    runtime.PresenceSessionLost,
  ])
  runtime.unsubscribe(reconnecting)
  runtime.unsubscribe(observer)
  runtime.close(owner)
}

@target(javascript)
pub fn issue44_ripple_cancellation_during_dispatch_keeps_independent_subscribers_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  callbacks.on_event("connect_document_success", connected(0))
  let seen = transport_js.new_cell([])
  let victim =
    runtime.subscribe_ripples(owner, fn(_) {
      transport_js.set_cell(seen, ["victim", ..transport_js.get_cell(seen)])
    })
  let survivor =
    runtime.subscribe_ripples(owner, fn(_) {
      transport_js.set_cell(seen, ["survivor", ..transport_js.get_cell(seen)])
    })
  let canceller =
    runtime.subscribe_ripples(owner, fn(_) { runtime.unsubscribe(victim) })
  let payload =
    frame.encode_signal("peer", json.string("hello")) |> json.to_string
  callbacks.on_event("signal", payload)
  runtime.unsubscribe(canceller)
  callbacks.on_close()
  callbacks.on_join()
  callbacks.on_event("connect_document_success", connected(0))
  callbacks.on_event("signal", payload)
  transport_js.get_cell(seen) |> expect.to_equal(["survivor", "survivor"])
  runtime.unsubscribe(survivor)
  runtime.close(owner)
}

@target(javascript)
pub fn issue44_ripple_dispatch_retires_an_old_session_after_reentrant_reconnect_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  callbacks.on_event("connect_document_success", connected(0))
  let seen = transport_js.new_cell(0)
  let observer =
    runtime.subscribe_ripples(owner, fn(_) {
      transport_js.set_cell(seen, transport_js.get_cell(seen) + 1)
    })
  let reconnecting =
    runtime.subscribe_ripples(owner, fn(_) {
      callbacks.on_close()
      callbacks.on_join()
      callbacks.on_event(
        "connect_document_success",
        summary_connected("new", 0) |> json.to_string,
      )
    })
  let payload = frame.encode_signal("peer", json.null()) |> json.to_string
  callbacks.on_event("signal", payload)
  transport_js.get_cell(seen) |> expect.to_equal(0)
  runtime.unsubscribe(reconnecting)
  callbacks.on_event("signal", payload)
  transport_js.get_cell(seen) |> expect.to_equal(1)
  runtime.unsubscribe(observer)
  runtime.close(owner)
}

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "ephemeralTraversalSteps")
fn ephemeral_traversal_steps(runtime: runtime.Runtime, work: fn() -> Nil) -> Int

@target(javascript)
pub fn issue44_active_subscription_dispatch_visits_lists_linearly_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  callbacks.on_event("connect_document_success", connected(0))
  let seen = transport_js.new_cell(0)
  let count = 32
  let subscriptions =
    list.flat_map(list.repeat(Nil, count), fn(_) {
      [
        runtime.subscribe_presence(owner, fn(_) {
          transport_js.set_cell(seen, transport_js.get_cell(seen) + 1)
        }),
        runtime.subscribe_ripples(owner, fn(_) {
          transport_js.set_cell(seen, transport_js.get_cell(seen) + 1)
        }),
      ]
    })
  transport_js.set_cell(seen, 0)
  let steps =
    ephemeral_traversal_steps(owner, fn() {
      callbacks.on_event("presence_state", "{}")
      callbacks.on_event(
        "signal",
        frame.encode_signal("peer", json.null()) |> json.to_string,
      )
    })
  transport_js.get_cell(seen) |> expect.to_equal(64)
  { steps <= count * 4 } |> expect.to_be_true()
  list.each(subscriptions, runtime.unsubscribe)
  runtime.close(owner)
}

@target(javascript)
pub fn early_transport_close_completes_readiness_once_test() -> Nil {
  let outcomes = transport_js.new_cell([])
  let #(owner, callbacks, _) =
    manual_runtime(fn(outcome) {
      transport_js.set_cell(outcomes, [
        outcome,
        ..transport_js.get_cell(outcomes)
      ])
    })
  callbacks.on_close()
  runtime.diagnostics(owner).phase
  |> expect.to_equal("failed: transport closed before initial readiness")
  callbacks.on_close()
  callbacks.on_join()
  transport_js.get_cell(outcomes) |> list.length |> expect.to_equal(1)
  let assert [Error(_)] = transport_js.get_cell(outcomes)
  runtime.close(owner)
}

@target(javascript)
pub fn throwing_pact_observer_cannot_skip_outbound_signoffs_test() -> Nil {
  use count, _ <- with_reporter(False)
  let sluice = sluice_js.start(tenant: "default", document: "throw-pact")
  let a = sluice_js.connect(sluice, "a")
  let b = sluice_js.connect(sluice, "b")
  sluice_js.settle(sluice)
  let assert Ok(pact_a) = watershed.create_pact_map(a)
  watershed.set(watershed.root(a), "pact", watershed.pact_map_handle_of(pact_a))
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(b), "pact")
  let assert Ok(pact_b) = watershed.resolve_pact_map(b, handle)
  watershed.subscribe_pact_map(pact_b, fn(_) { panic as "pact observer fault" })
  watershed.pact_map_set(pact_a, "agreement", json.string("accepted"))
  sluice_js.settle(sluice)
  watershed.pact_map_get(pact_a, "agreement")
  |> expect.to_equal(Ok(json.string("accepted")))
  watershed.pact_map_get(pact_b, "agreement")
  |> expect.to_equal(Ok(json.string("accepted")))
  count() |> expect.to_equal(2)
  watershed.close(a)
  watershed.close(b)
}

@target(javascript)
pub fn immediate_acquire_callback_cannot_resurrect_a_closed_runtime_test() -> Nil {
  let #(owner, callbacks, _) = manual_runtime(fn(_) { Nil })
  callbacks.on_event("connect_document_success", connected(0))
  let assert Ok(address) = runtime.create_fifo_work_queue(owner)
  let _id =
    runtime.fifo_work_queue_acquire_with_outcome(owner, address, fn(_) {
      runtime.close(owner)
    })
  runtime.diagnostics(owner).phase |> expect.to_equal("failed: runtime closed")
}

@target(javascript)
pub fn aborting_waiters_commits_terminal_state_before_callbacks_test() -> Nil {
  use count, _ <- with_reporter(False)
  let sluice = sluice_js.start(tenant: "default", document: "abort-waiters")
  let document = sluice_js.connect(sluice, "a")
  sluice_js.settle(sluice)
  let assert Ok(queue) = watershed.create_fifo_work_queue(document)
  watershed.set(
    watershed.root(document),
    "queue",
    watershed.fifo_work_queue_handle_of(queue),
  )
  sluice_js.settle(sluice)
  let calls = transport_js.new_cell([])
  let _first =
    watershed.fifo_work_queue_acquire_with_outcome(queue, fn(outcome) {
      transport_js.set_cell(calls, [outcome, ..transport_js.get_cell(calls)])
      case transport_js.get_cell(calls) {
        [_] -> watershed.close(document)
        _ -> Nil
      }
    })
  let _second =
    watershed.fifo_work_queue_acquire_with_outcome(queue, fn(_) {
      panic as "outcome fault"
    })
  watershed.close(document)
  transport_js.get_cell(calls)
  |> expect.to_equal([fifo_work_queue_kernel.Aborted])
  count() |> expect.to_equal(1)
  runtime.diagnostics(watershed.runtime_of(document)).phase
  |> expect.to_equal("failed: runtime closed")
}

@target(javascript)
pub fn resolved_waiters_are_removed_before_a_callback_closes_the_document_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "resolved-waiter")
  let document = sluice_js.connect(sluice, "a")
  sluice_js.settle(sluice)
  let assert Ok(queue) = watershed.create_fifo_work_queue(document)
  watershed.set(
    watershed.root(document),
    "queue",
    watershed.fifo_work_queue_handle_of(queue),
  )
  watershed.fifo_work_queue_add(queue, json.string("job"))
  sluice_js.settle(sluice)
  let calls = transport_js.new_cell([])
  let _id =
    watershed.fifo_work_queue_acquire_with_outcome(queue, fn(outcome) {
      transport_js.set_cell(calls, [outcome, ..transport_js.get_cell(calls)])
      case transport_js.get_cell(calls) {
        [_] -> watershed.close(document)
        _ -> Nil
      }
    })
  sluice_js.settle(sluice)
  let assert [fifo_work_queue_kernel.AcquiredItem(_, _)] =
    transport_js.get_cell(calls)
  runtime.diagnostics(watershed.runtime_of(document)).phase
  |> expect.to_equal("failed: runtime closed")
}

@target(javascript)
pub fn failure_state_is_visible_inside_on_ready_test() -> Nil {
  let reference = transport_js.new_cell(None)
  let observed = transport_js.new_cell("")
  let #(owner, callbacks, _) =
    manual_runtime(fn(_) {
      let assert Some(owner) = transport_js.get_cell(reference)
      transport_js.set_cell(observed, runtime.diagnostics(owner).phase)
      runtime.close(owner)
    })

  transport_js.set_cell(reference, Some(owner))
  callbacks.on_event(
    "connect_document_error",
    "{\"code\":403,\"message\":\"refused\"}",
  )
  transport_js.get_cell(observed) |> expect.to_equal("failed: refused")
  runtime.diagnostics(owner).phase |> expect.to_equal("failed: runtime closed")
}

fn summary_connect_message() -> message.ConnectMessage {
  message.ConnectMessage(
    tenant_id: "default",
    document_id: "summary",
    token: Some("fixture-only"),
    client: types.Client(
      mode: types.WriteMode,
      details: types.ClientDetails(
        capabilities: types.ClientCapabilities(interactive: True),
        client_type: None,
        environment: None,
        device: None,
      ),
      permission: [],
      user: token.User("reader", dict.new()),
      scopes: ["doc:read", "doc:write", "summary:write"],
      timestamp: None,
    ),
    versions: ["^0.1.0"],
    driver_version: None,
    mode: types.WriteMode,
    nonce: None,
    epoch: None,
    supported_features: None,
    relay_user_agent: None,
  )
}

fn summary_connected(client_id: String, checkpoint: Int) -> json.Json {
  frame.encode_connected(
    client_id: client_id,
    tenant_id: "default",
    document_id: "summary",
    scopes: ["doc:read", "doc:write", "summary:write"],
    checkpoint_sequence_number: checkpoint,
    initial_clients: [client_id, "peer"],
    initial_messages: [],
    timestamp: 0,
    presence_v1: False,
  )
}

fn summary_proposal(client: Option(String), sequence: Int) -> frame.Sequenced {
  frame.Sequenced(
    client_id: client,
    sequence_number: sequence,
    minimum_sequence_number: 0,
    client_sequence_number: 1,
    reference_sequence_number: 0,
    operation_type: "summarize",
    contents: json.object([
      #("handle", json.string("tree")),
      #("message", json.string("summary")),
      #("parents", json.array([], json.string)),
      #("head", json.string("")),
    ]),
    metadata: None,
    timestamp: 0,
    data: None,
    compression: None,
  )
}

fn summary_response(
  sequence: Int,
  proposal: Int,
  accepted: Bool,
) -> frame.Sequenced {
  frame.Sequenced(
    ..summary_proposal(None, sequence),
    client_sequence_number: -1,
    operation_type: case accepted {
      True -> "summaryAck"
      False -> "summaryNack"
    },
    contents: json.object([
      #(
        "summaryProposal",
        json.object([#("summarySequenceNumber", json.int(proposal))]),
      ),
      #("handle", json.string("published")),
      #("message", json.string("rejected")),
    ]),
  )
}

@target(javascript)
pub type SummaryFixture {
  SummaryFixture(
    connect: fn(String, Int) -> Nil,
    rejoin: fn(String, Int) -> Nil,
    disconnect: fn() -> Nil,
    receive: fn(String) -> Nil,
    summarize: fn() -> Promise(String),
    next_submission: fn() -> Promise(String),
    pending: fn() -> Bool,
    attach: fn() -> Nil,
    edit: fn() -> Nil,
    submissions: fn() -> List(String),
    flush: fn() -> Nil,
    advance: fn(Int) -> Nil,
    since_summary: fn() -> Int,
    next_sequence: fn() -> Option(Int),
    close: fn() -> Nil,
  )
}

@target(javascript)
fn summary_fixture() -> SummaryFixture {
  summary_fixture_with_clock(False)
}

@target(javascript)
fn summary_fixture_with_clock(hold_flush: Bool) -> SummaryFixture {
  let reference = transport_js.new_cell(None)
  let submitted = transport_js.new_cell(None)
  let submissions = transport_js.new_cell([])
  let scheduled = transport_js.new_cell([])
  let edit_number = transport_js.new_cell(0)
  let clock = sluice_js.start(tenant: "default", document: "summary-clock")
  let owner =
    runtime.start_with_transport(
      http_base_url: "https://summary.invalid",
      connect_message: summary_connect_message(),
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(event, payload) {
            case event {
              "submitOp" ->
                transport_js.set_cell(
                  submissions,
                  list.append(transport_js.get_cell(submissions), [
                    json.to_string(payload),
                  ]),
                )
              _ -> Nil
            }
            case event, transport_js.get_cell(submitted) {
              "submitOp", Some(resolve) -> {
                transport_js.set_cell(submitted, None)
                resolve(json.to_string(payload))
              }
              _, _ -> Nil
            }
          },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(outcome) { outcome |> expect.to_be_ok },
    )
  case hold_flush {
    False -> runtime.set_scheduler(owner, sluice_js.scheduler(clock))
    True ->
      runtime.set_scheduler(
        owner,
        transport_js.Scheduler(
          now_milliseconds: fn() { 0 },
          schedule: fn(action, delay) {
            case delay > 0 {
              True -> sluice_js.scheduler(clock).schedule(action, delay)
              False -> {
                transport_js.set_cell(
                  scheduled,
                  list.append(transport_js.get_cell(scheduled), [action]),
                )
                fn() { Nil }
              }
            }
          },
        ),
      )
  }
  let assert Some(callbacks) = transport_js.get_cell(reference)
  SummaryFixture(
    connect: fn(client, checkpoint) {
      callbacks.on_event(
        "connect_document_success",
        summary_connected(client, checkpoint) |> json.to_string,
      )
    },
    rejoin: fn(client, checkpoint) {
      callbacks.on_join()
      callbacks.on_event(
        "connect_document_success",
        summary_connected(client, checkpoint) |> json.to_string,
      )
    },
    disconnect: callbacks.on_close,
    receive: fn(raw) { callbacks.on_event("op", raw) },
    summarize: fn() {
      runtime.summarize(owner)
      |> promise.map(fn(outcome) {
        case outcome {
          Ok(version) -> "ok:" <> version
          Error(reason) -> "error:" <> reason
        }
      })
    },
    next_submission: fn() {
      let #(submitted_promise, resolve) = promise.start()
      transport_js.set_cell(submitted, Some(resolve))
      submitted_promise
    },
    pending: fn() { runtime.diagnostics(owner).summary_pending },
    attach: fn() {
      let address = runtime.create_counter(owner) |> expect.to_be_ok
      runtime.set_checked(
        owner,
        "watershed/root",
        "counter",
        handle.encode_handle(address),
      )
      |> expect.to_equal(Ok(Nil))
    },
    edit: fn() {
      let number = transport_js.get_cell(edit_number) + 1
      transport_js.set_cell(edit_number, number)
      runtime.set_checked(owner, "watershed/root", "after", json.int(number))
      |> expect.to_equal(Ok(Nil))
    },
    submissions: fn() { transport_js.get_cell(submissions) },
    flush: fn() {
      let actions = transport_js.get_cell(scheduled)
      transport_js.set_cell(scheduled, [])
      list.each(actions, fn(action) { action() })
    },
    next_sequence: fn() {
      runtime.diagnostics(owner).next_client_sequence_number
    },
    advance: fn(ms) { sluice_js.advance(clock, ms) },
    since_summary: fn() { runtime.diagnostics(owner).operations_since_summary },
    close: fn() { runtime.close(owner) },
  )
}

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "summaryOwnership")
fn summary_ownership_ffi(
  make_fixture: fn() -> SummaryFixture,
  proposal: fn(String, Int) -> String,
  response: fn(Int, Int, Bool) -> String,
) -> Promise(Nil)

@target(javascript)
pub fn check_summary_ownership() -> Promise(Nil) {
  summary_ownership_ffi(
    summary_fixture,
    fn(client, sequence) {
      summary_proposal(
        case client {
          "" -> None
          client -> Some(client)
        },
        sequence,
      )
      |> frame.encode_sequenced
      |> json.to_string
    },
    fn(sequence, proposal, accepted) {
      summary_response(sequence, proposal, accepted)
      |> frame.encode_sequenced
      |> json.to_string
    },
  )
}

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "summaryAttachmentOrdering")
fn summary_attachment_ordering_ffi(
  make_fixture: fn() -> SummaryFixture,
) -> Promise(Nil)

@target(javascript)
pub fn check_summary_attachment_ordering() -> Promise(Nil) {
  summary_attachment_ordering_ffi(fn() { summary_fixture_with_clock(True) })
}

@target(erlang)
@external(erlang, "summary_storage_test", "with_storage")
fn with_summary_storage(work: fn(Int) -> Nil) -> Nil

@target(erlang)
fn summary_actor(port: Int) {
  summary_actor_with_push(port, False)
}

@target(erlang)
fn summary_actor_with_push(port: Int, fail_push: Bool) {
  let callbacks = process.new_subject()
  let submissions = process.new_subject()
  let assert Ok(owner) =
    runtime_beam.start_with_transport(
      host: "127.0.0.1",
      port: port,
      connect_message: summary_connect_message(),
      transport: runtime_beam.Transport(connect: fn(handlers) {
        process.send(callbacks, handlers)
      }),
    )
  let assert Ok(handlers) = process.receive(callbacks, 1000)
  handlers.on_ready(
    runtime_beam.TransportHandle(
      push: fn(event, payload) {
        case event {
          "submitOp" -> process.send(submissions, payload)
          _ -> Nil
        }
        case event == "submitOp" && fail_push {
          True -> Error("fixture push failure")
          False -> Ok(Nil)
        }
      },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  handlers.on_event("connect_document_success", summary_connected("local", 0))
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  #(owner, handlers, callbacks, submissions)
}

@target(erlang)
fn issue29_map_read(owner: process.Subject(runtime_beam.Msg), root: String) {
  process.call(owner, waiting: 300, sending: runtime_beam.GetValue(
    root,
    "kept",
    _,
  ))
}

@target(erlang)
fn issue29_persisted_actor(fail_push: Bool) {
  let session =
    fluid_ids.session_id("30000000-0000-4000-8000-000000000003")
    |> expect.to_be_ok()
  let view =
    fluid_ids.stable_id("80000000-0000-4000-8000-000000000008")
    |> expect.to_be_ok()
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
      session,
      view,
    )
    |> expect.to_be_ok()
  let assert runtime_core.Complete(core) =
    runtime_core.bootstrap_document(
      runtime_fixture.connected("local", [], 0),
      summary,
    )
    |> expect.to_be_ok()
  let joining =
    frame.Sequenced(
      ..summary_proposal(None, 1),
      client_sequence_number: -1,
      operation_type: "join",
      contents: json.null(),
      data: Some(frame.system_join_data("local")),
    )
  let envelope =
    json.parse(
      json.to_string(frame.encode_operation_event([joining])),
      socket.operation_envelopes_decoder(),
    )
    |> expect.to_be_ok()
  let assert [joining] = envelope.ops
  let #(core, _) =
    runtime_core.handle_envelope(core, joining) |> expect.to_be_ok()
  let checkpoint =
    recovery.capture(core, "default", "summary") |> expect.to_be_ok()
  let connections = process.new_subject()
  let submissions = process.new_subject()
  let owner =
    runtime_beam.start_with_transport_and_checkpoint(
      host: "unused.invalid",
      port: 0,
      connect_message: summary_connect_message(),
      transport: runtime_beam.Transport(connect: fn(callbacks) {
        process.send(connections, callbacks)
      }),
      checkpoint: checkpoint,
    )
    |> expect.to_be_ok()
  let callbacks = process.receive(connections, 1000) |> expect.to_be_ok()
  callbacks.on_ready(
    runtime_beam.TransportHandle(
      push: fn(event, payload) {
        case event {
          "submitOp" -> process.send(submissions, payload)
          _ -> Nil
        }
        case event == "submitOp" && fail_push {
          True -> Error("fixture push failure")
          False -> Ok(Nil)
        }
      },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  callbacks.on_event("connect_document_success", summary_connected("new", 1))
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      frame.Sequenced(
        ..summary_proposal(None, 2),
        client_sequence_number: -1,
        operation_type: "leave",
        contents: json.null(),
        data: Some(frame.system_leave_data("local")),
      ),
      frame.Sequenced(
        ..summary_proposal(None, 3),
        client_sequence_number: -1,
        operation_type: "join",
        contents: json.null(),
        data: Some(frame.system_join_data("new")),
      ),
    ]),
  )
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  runtime_beam.pending_checkpoint(owner) |> expect.to_be_ok()
  #(owner, callbacks, connections, submissions)
}

@target(erlang)
pub fn issue29_fatal_nack_preserves_readable_pending_checkpoint_test() {
  let #(owner, callbacks, _, submissions) = issue29_persisted_actor(False)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  let checkpoint = runtime_beam.pending_checkpoint(owner)
  checkpoint
  |> expect.to_equal(Error("invalid checkpoint submission metadata"))
  process.receive(submissions, 1000) |> expect.to_be_ok()
  callbacks.on_event("nack", issue29_fatal_nack())
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  runtime_beam.pending_checkpoint(owner) |> expect.to_equal(checkpoint)
  let observation = runtime_beam.connection_observation(owner)
  observation.phase |> expect.to_equal("suspended")
  observation.error |> expect.to_be_some()
  runtime_beam.set_checked(owner, root, "unsafe", json.int(8))
  |> expect.to_be_error()
  process.receive(submissions, 0) |> expect.to_be_error()
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
fn issue29_fatal_nack() {
  let payload =
    json.object([
      #(
        "nacks",
        json.array(
          [
            json.object([
              #("sequenceNumber", json.int(0)),
              #(
                "content",
                json.object([
                  #("code", json.int(403)),
                  #(
                    "type",
                    json.string(nack.nack_error_type_to_string(
                      nack.InvalidScopeError,
                    )),
                  ),
                  #("message", json.string("scope refused")),
                ]),
              ),
            ]),
          ],
          fn(value) { value },
        ),
      ),
    ])
  let decoded =
    json.parse(json.to_string(payload), socket.nacks_decoder())
    |> expect.to_be_ok()
  let assert [item] = decoded
  item.content.error_type |> expect.to_equal(nack.InvalidScopeError)
  payload
}

@target(erlang)
pub fn issue29_malformed_frame_preserves_readable_pending_checkpoint_test() {
  let #(owner, callbacks, _, _) = issue29_persisted_actor(False)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  let checkpoint = runtime_beam.pending_checkpoint(owner)
  checkpoint
  |> expect.to_equal(Error("invalid checkpoint submission metadata"))
  callbacks.on_event("op", json.object([]))
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  runtime_beam.pending_checkpoint(owner) |> expect.to_equal(checkpoint)
  runtime_beam.connection_observation(owner).phase
  |> expect.to_equal("suspended")
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_ordinary_push_failure_preserves_accepted_edit_test() {
  let #(owner, _, _, submissions) = issue29_persisted_actor(True)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Error("fixture push failure"))
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  runtime_beam.pending_checkpoint(owner) |> expect.to_be_error()
  runtime_beam.pending_summary_evidence(owner) |> expect.to_be_ok()
  runtime_beam.connection_observation(owner).phase
  |> expect.to_equal("suspended")
  process.receive(submissions, 1000) |> expect.to_be_ok()
  runtime_beam.set_checked(owner, root, "unsafe", json.int(8))
  |> expect.to_be_error()
  process.receive(submissions, 0) |> expect.to_be_error()
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
fn issue29_tree_checkpoint_failure(event: String, payload: json.Json) {
  let #(owner, callbacks, _, _) = issue29_persisted_actor(False)
  runtime_beam.tree_edit_view(
    owner,
    "A/_C",
    identifier_fixture.full_view(),
    tree_types.SetField(["child", "label"], tree_types.StringValue("kept")),
  )
  |> expect.to_equal(Ok(Nil))
  let checkpoint = runtime_beam.pending_checkpoint(owner) |> expect.to_be_ok()
  let summary =
    runtime_beam.pending_summary_evidence(owner) |> expect.to_be_ok()
  callbacks.on_event(event, payload)
  runtime_beam.tree_read(owner, "A/_C", ["child", "label"])
  |> expect.to_equal(Ok(Some(tree_types.StringValue("kept"))))
  runtime_beam.pending_checkpoint(owner) |> expect.to_equal(Ok(checkpoint))
  runtime_beam.pending_summary_evidence(owner) |> expect.to_equal(Ok(summary))
  runtime_beam.connection_observation(owner).pending_tree_count
  |> expect.to_equal(1)
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_fatal_nack_preserves_pending_tree_checkpoint_test() {
  issue29_tree_checkpoint_failure("nack", issue29_fatal_nack())
}

@target(erlang)
pub fn issue29_malformed_frame_preserves_pending_tree_checkpoint_test() {
  issue29_tree_checkpoint_failure("op", json.object([]))
}

@target(erlang)
pub fn issue29_malformed_nack_preserves_pending_tree_checkpoint_test() {
  issue29_tree_checkpoint_failure("nack", json.object([]))
}

@target(erlang)
pub fn issue29_malformed_connect_success_preserves_pending_tree_checkpoint_test() {
  issue29_tree_checkpoint_failure("connect_document_success", json.object([]))
}

@target(erlang)
pub fn issue29_malformed_connect_error_preserves_pending_tree_checkpoint_test() {
  issue29_tree_checkpoint_failure("connect_document_error", json.object([]))
}

@target(erlang)
pub fn issue29_ordinary_callback_can_read_and_write_synchronously_test() {
  let #(owner, _, _, _) = summary_actor(0)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let received = process.new_subject()
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) {
      case event {
        channel.MapEvent(map_kernel.ValueChanged("kept", _, _, _)) -> {
          let read = issue29_map_read(owner, root)
          let write =
            runtime_beam.set_checked(owner, root, "from-callback", json.int(9))
          process.send(received, #(read, write))
        }
        _ -> Nil
      }
    }),
  )
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  process.receive(received, 1000)
  |> expect.to_equal(Ok(#(Ok(json.int(7)), Ok(Nil))))
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_throwing_callback_does_not_stop_other_delivery_test() {
  let #(owner, _, _, _) = summary_actor(0)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let received = process.new_subject()
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) { process.send(received, event) }),
  )
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(_) { panic as "fixture callback failure" }),
  )
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  process.receive(received, 1000)
  |> expect.to_equal(
    Ok(
      channel.MapEvent(map_kernel.ValueChanged(
        "kept",
        None,
        Some(json.int(7)),
        True,
      )),
    ),
  )
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  runtime_beam.set_checked(owner, root, "kept", json.int(8))
  |> expect.to_equal(Ok(Nil))
  process.receive(received, 1000)
  |> expect.to_equal(
    Ok(
      channel.MapEvent(map_kernel.ValueChanged(
        "kept",
        Some(json.int(7)),
        Some(json.int(8)),
        True,
      )),
    ),
  )
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
@external(erlang, "summary_storage_test", "with_held_storage")
fn with_held_summary_storage(work: fn(Int, process.Pid) -> Nil) -> Nil

@target(erlang)
@external(erlang, "summary_storage_test", "await_held")
fn await_held_summary(server: process.Pid) -> Result(Nil, String)

@target(erlang)
@external(erlang, "summary_storage_test", "release")
fn release_summary(server: process.Pid, status: Int) -> Nil

@target(erlang)
@external(erlang, "summary_storage_test", "await_closed")
fn await_closed_summary(server: process.Pid) -> Result(Nil, String)

@target(erlang)
@external(erlang, "summary_storage_test", "with_failure_log")
fn with_summary_failure_log(work: fn() -> Nil) -> Nil

@target(erlang)
@external(erlang, "summary_storage_test", "await_failure_log")
fn await_summary_failure_log() -> Result(String, String)

@target(erlang)
@external(erlang, "summary_storage_test", "late_completion")
fn deliver_late_summary(
  owner: process.Subject(runtime_beam.Msg),
  generation: Int,
  attempt: Int,
) -> Nil

@target(erlang)
@external(erlang, "beam_socket_test", "with_owned_workers")
fn with_owned_workers(work: fn() -> Nil) -> Nil

@target(erlang)
@external(erlang, "beam_socket_test", "with_socket")
fn with_default_socket(
  ready: Bool,
  connected: String,
  work: fn(Int, process.Pid) -> Nil,
) -> Nil

@target(erlang)
@external(erlang, "beam_socket_test", "await_join")
fn await_default_join(server: process.Pid) -> Result(Nil, String)

@target(erlang)
@external(erlang, "beam_socket_test", "await_closed")
fn await_default_closed(server: process.Pid) -> Result(Nil, String)

@target(erlang)
@external(erlang, "beam_socket_test", "kill_runtime")
fn kill_runtime(owner: process.Pid) -> Nil

@target(erlang)
@external(erlang, "beam_socket_test", "kill_current_worker")
fn kill_current_worker() -> Nil

@target(erlang)
fn issue29_default_exit(ready: Bool) {
  use port, server <- with_default_socket(
    ready,
    json.to_string(summary_connected("local", 0)),
  )
  let owner =
    runtime_beam.start(
      host: "127.0.0.1",
      port: port,
      path: "/socket",
      tenant: "default",
      document: "summary",
      connect_message: summary_connect_message(),
    )
    |> expect.to_be_ok()
  await_default_join(server) |> expect.to_equal(Ok(Nil))
  case ready {
    True -> runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
    False -> Nil
  }
  kill_runtime(process.subject_owner(owner) |> expect.to_be_ok())
  await_default_closed(server) |> expect.to_equal(Ok(Nil))
}

@target(erlang)
pub fn issue29_default_actor_exit_during_join_closes_socket_test() {
  issue29_default_exit(False)
}

@target(erlang)
pub fn issue29_default_actor_exit_after_ready_closes_socket_test() {
  issue29_default_exit(True)
}

@target(erlang)
pub fn issue29_default_generation_retirement_closes_old_socket_test() {
  use port, server <- with_default_socket(
    True,
    json.to_string(summary_connected("local", 0)),
  )
  let owner =
    runtime_beam.start(
      host: "127.0.0.1",
      port: port,
      path: "/socket",
      tenant: "default",
      document: "summary",
      connect_message: summary_connect_message(),
    )
    |> expect.to_be_ok()
  await_default_join(server) |> expect.to_equal(Ok(Nil))
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  process.send(owner, runtime_beam.DropChannel)
  runtime_beam.connection_observation(owner).phase
  |> expect.to_equal("reconnecting")
  await_default_closed(server) |> expect.to_equal(Ok(Nil))
  kill_runtime(process.subject_owner(owner) |> expect.to_be_ok())
}

@target(erlang)
pub fn issue29_shutdown_cancels_blocked_ordinary_delivery_test() {
  let #(owner, _, _, _) = summary_actor(0)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let started = process.new_subject()
  let late = process.new_subject()
  // Newest subscriber runs first. Shutdown must cancel it and the next one.
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(_) { process.send(late, Nil) }),
  )
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(_) {
      let gate = process.new_subject()
      process.send(started, #(process.self(), gate))
      let _ = process.receive_forever(gate)
      process.send(late, Nil)
    }),
  )
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  let #(worker, gate) = process.receive(started, 1000) |> expect.to_be_ok()
  let monitor = process.monitor(worker)
  process.send(owner, runtime_beam.Shutdown)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> expect.to_equal(Ok(Nil))
  process.demonitor_process(monitor)
  process.send(gate, Nil)
  process.receive(late, 0) |> expect.to_be_error()
}

@target(erlang)
pub fn issue29_generation_retirement_cancels_old_ordinary_delivery_test() {
  use <- with_owned_workers
  let #(owner, callbacks, connections, _) = summary_actor(0)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let started = process.new_subject()
  let received = process.new_subject()
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) { process.send(received, event) }),
  )
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) {
      case event {
        channel.MapEvent(map_kernel.ValueChanged("kept", None, _, _)) -> {
          let gate = process.new_subject()
          process.send(started, #(process.self(), gate))
          let _ = process.receive_forever(gate)
        }
        _ -> Nil
      }
    }),
  )
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  let #(worker, gate) = process.receive(started, 1000) |> expect.to_be_ok()
  let monitor = process.monitor(worker)
  callbacks.on_close("retired")
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> expect.to_equal(Ok(Nil))
  process.demonitor_process(monitor)
  let current = process.receive(connections, 1000) |> expect.to_be_ok()
  current.on_ready(
    runtime_beam.TransportHandle(
      push: fn(_, _) { Ok(Nil) },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  current.on_event("connect_document_success", summary_connected("new", 0))
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  runtime_beam.set_checked(owner, root, "kept", json.int(8))
  |> expect.to_equal(Ok(Nil))
  process.receive(received, 1000)
  |> expect.to_equal(
    Ok(
      channel.MapEvent(map_kernel.ValueChanged(
        "kept",
        Some(json.int(7)),
        Some(json.int(8)),
        True,
      )),
    ),
  )
  process.send(gate, Nil)
  process.receive(received, 0) |> expect.to_be_error()
  kill_runtime(process.subject_owner(owner) |> expect.to_be_ok())
}

@target(erlang)
pub fn issue29_cancelled_callback_is_skipped_while_legacy_queue_stays_ordered_test() {
  use <- with_owned_workers
  let #(owner, _, _, _) = summary_actor(0)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let started = process.new_subject()
  let received = process.new_subject()
  let cancelled = process.new_subject()
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) { process.send(received, event) }),
  )
  let subscription =
    runtime_beam.subscribe_cancellable(owner, root, fn(event) {
      process.send(cancelled, event)
    })
    |> expect.to_be_ok()
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) {
      case event {
        channel.MapEvent(map_kernel.ValueChanged("kept", None, _, _)) -> {
          let gate = process.new_subject()
          process.send(started, gate)
          let _ = process.receive_forever(gate)
        }
        _ -> Nil
      }
    }),
  )
  runtime_beam.set_checked(owner, root, "kept", json.int(0))
  |> expect.to_equal(Ok(Nil))
  let gate = process.receive(started, 1000) |> expect.to_be_ok()
  let values = list.index_map(list.repeat(Nil, 129), fn(_, index) { index })
  list.each(list.drop(values, 1), fn(value) {
    runtime_beam.set_checked(owner, root, "kept", json.int(value))
    |> expect.to_equal(Ok(Nil))
  })
  runtime_beam.unsubscribe(subscription)
  process.send(gate, Nil)
  list.each(values, fn(value) {
    process.receive(received, 1000)
    |> expect.to_equal(
      Ok(
        channel.MapEvent(map_kernel.ValueChanged(
          "kept",
          case value {
            0 -> None
            _ -> Some(json.int(value - 1))
          },
          Some(json.int(value)),
          True,
        )),
      ),
    )
  })
  process.receive(cancelled, 0) |> expect.to_be_error()
  kill_runtime(process.subject_owner(owner) |> expect.to_be_ok())
}

@target(erlang)
pub fn issue29_abnormal_callback_worker_exit_does_not_strand_later_delivery_test() {
  use <- with_owned_workers
  let #(owner, _, _, _) = summary_actor(0)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let started = process.new_subject()
  let received = process.new_subject()
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) { process.send(received, event) }),
  )
  process.send(
    owner,
    runtime_beam.Subscribe(root, fn(event) {
      case event {
        channel.MapEvent(map_kernel.ValueChanged("kept", None, _, _)) -> {
          process.send(started, process.self())
          kill_current_worker()
        }
        _ -> Nil
      }
    }),
  )
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  let worker = process.receive(started, 1000) |> expect.to_be_ok()
  let monitor = process.monitor(worker)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> expect.to_equal(Ok(Nil))
  process.demonitor_process(monitor)
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  runtime_beam.set_checked(owner, root, "kept", json.int(8))
  |> expect.to_equal(Ok(Nil))
  process.receive(received, 1000)
  |> expect.to_equal(
    Ok(
      channel.MapEvent(map_kernel.ValueChanged(
        "kept",
        Some(json.int(7)),
        Some(json.int(8)),
        True,
      )),
    ),
  )
  process.receive(received, 0) |> expect.to_be_error()
  kill_runtime(process.subject_owner(owner) |> expect.to_be_ok())
}

@target(erlang)
fn issue29_summary_actor_exit(shutdown: Bool) {
  use port, server <- with_held_summary_storage
  use <- with_owned_workers
  let #(owner, _, _, _) = summary_actor(port)
  let reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(reply))
  await_held_summary(server) |> expect.to_equal(Ok(Nil))
  case shutdown {
    True -> {
      process.send(owner, runtime_beam.Shutdown)
      process.receive(reply, 1000) |> expect.to_be_ok() |> expect.to_be_error()
      process.receive(reply, 0) |> expect.to_be_error()
    }
    False -> kill_runtime(process.subject_owner(owner) |> expect.to_be_ok())
  }
  await_closed_summary(server) |> expect.to_equal(Ok(Nil))
}

@target(erlang)
pub fn issue29_summary_shutdown_cancels_real_http_and_settles_once_test() {
  issue29_summary_actor_exit(True)
}

@target(erlang)
pub fn issue29_summary_actor_kill_cancels_real_http_test() {
  issue29_summary_actor_exit(False)
}

@target(erlang)
pub fn issue29_summary_timeout_cancels_real_http_and_settles_once_test() {
  use port, server <- with_held_summary_storage
  let #(owner, _, _, submissions) = summary_actor(port)
  let reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(reply))
  await_held_summary(server) |> expect.to_equal(Ok(Nil))
  process.send(owner, runtime_beam.SummaryTimedOut(1))
  process.receive(reply, 1000) |> expect.to_be_ok() |> expect.to_be_error()
  await_closed_summary(server) |> expect.to_equal(Ok(Nil))
  deliver_late_summary(owner, 0, 1)
  runtime_beam.connection_observation(owner).phase |> expect.to_equal("ready")
  process.receive(submissions, 0) |> expect.to_be_error()
  process.receive(reply, 0) |> expect.to_be_error()
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_summary_http_failure_preserves_concurrent_edit_test() {
  use port, server <- with_held_summary_storage
  let #(owner, _, _, submissions) = summary_actor(port)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(reply))
  await_held_summary(server) |> expect.to_equal(Ok(Nil))
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  process.receive(submissions, 1000) |> expect.to_be_ok()
  release_summary(server, 503)
  process.receive(reply, 1000) |> expect.to_be_ok() |> expect.to_be_error()
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  runtime_beam.connection_observation(owner).phase |> expect.to_equal("ready")
  process.receive(submissions, 0) |> expect.to_be_error()
  process.receive(reply, 0) |> expect.to_be_error()
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_automatic_summary_http_failure_reports_reason_test() {
  use <- with_summary_failure_log
  use port, server <- with_held_summary_storage
  let #(owner, callbacks, _, submissions) = summary_actor(port)
  process.send(
    owner,
    runtime_beam.SetAutoSummary(Some(
      summary_policy.policy()
      |> summary_policy.with_threshold(1)
      |> summary_policy.with_jitter_milliseconds(0),
    )),
  )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([
      frame.Sequenced(
        ..summary_proposal(None, 1),
        client_sequence_number: -1,
        operation_type: "noop",
        contents: json.null(),
      ),
    ]),
  )
  await_held_summary(server) |> expect.to_equal(Ok(Nil))
  release_summary(server, 503)
  let reason = await_summary_failure_log() |> expect.to_be_ok()
  string.contains(reason, "503") |> expect.to_be_true()
  runtime_beam.connection_observation(owner).phase |> expect.to_equal("ready")
  process.receive(submissions, 0) |> expect.to_be_error()
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_held_summary_keeps_actor_responsive_and_sequence_live_test() {
  use port, server <- with_held_summary_storage
  let #(owner, callbacks, _, submissions) = summary_actor(port)
  let root = runtime_beam.resolve_root(owner) |> expect.to_be_ok()
  let reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(reply))
  await_held_summary(server) |> expect.to_equal(Ok(Nil))
  // These must complete before the real HTTP response is released.
  process.call(owner, waiting: 300, sending: runtime_beam.GetSize(root, _))
  |> expect.to_equal(0)
  runtime_beam.set_checked(owner, root, "kept", json.int(7))
  |> expect.to_equal(Ok(Nil))
  let edit = process.receive(submissions, 1000) |> expect.to_be_ok()
  let edit_csn = issue32_submitted_csn([#("submitOp", edit)])
  release_summary(server, 201)
  let summary = process.receive(submissions, 1000) |> expect.to_be_ok()
  let raw =
    json.parse(json.to_string(summary), decode.dynamic) |> expect.to_be_ok()
  let submitted = frame.decode_submit_operation(raw) |> expect.to_be_ok()
  let assert [[proposal]] = submitted.batches
  { proposal.client_sequence_number > edit_csn } |> expect.to_be_true()
  proposal.reference_sequence_number |> expect.to_equal(0)
  proposal.operation_type |> expect.to_equal("summarize")
  let proposal =
    frame.Sequenced(
      ..summary_proposal(Some("local"), 1),
      client_sequence_number: proposal.client_sequence_number,
    )
  callbacks.on_event(
    "op",
    frame.encode_operation_event([proposal, summary_response(2, 1, True)]),
  )
  process.receive(reply, 1000) |> expect.to_equal(Ok(Ok("published")))
  process.receive(reply, 0) |> expect.to_be_error()
  issue29_map_read(owner, root) |> expect.to_equal(Ok(json.int(7)))
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
pub fn issue29_summary_disconnect_cancels_real_http_and_settles_once_test() {
  use port, server <- with_held_summary_storage
  let #(owner, callbacks, connections, submissions) = summary_actor(port)
  let reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(reply))
  await_held_summary(server) |> expect.to_equal(Ok(Nil))
  callbacks.on_close("retired")
  process.receive(reply, 1000) |> expect.to_be_ok() |> expect.to_be_error()
  await_closed_summary(server) |> expect.to_equal(Ok(Nil))
  let current = process.receive(connections, 1000) |> expect.to_be_ok()
  current.on_ready(
    runtime_beam.TransportHandle(
      push: fn(event, payload) {
        case event {
          "submitOp" -> process.send(submissions, payload)
          _ -> Nil
        }
        Ok(Nil)
      },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  current.on_event("connect_document_success", summary_connected("new", 0))
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  deliver_late_summary(owner, 0, 1)
  runtime_beam.connection_observation(owner).phase |> expect.to_equal("ready")
  process.receive(submissions, 0) |> expect.to_be_error()
  process.receive(reply, 0) |> expect.to_be_error()
  process.send(owner, runtime_beam.Shutdown)
}

@target(erlang)
fn summary_pending(
  owner: process.Subject(runtime_beam.Msg),
  reply: process.Subject(Result(String, String)),
) {
  // The synchronous call is a mailbox barrier after the delivered events.
  let _ = runtime_beam.operations_since_summary(owner)
  process.receive(reply, 0) |> expect.to_be_error
}

@target(erlang)
pub fn summary_ownership_ignores_peer_and_anonymous_proposals_test() {
  use port <- with_summary_storage
  list.each([Some("peer"), None], fn(peer) {
    list.each([True, False], fn(accepted) {
      list.each([True, False], fn(local_first) {
        let #(owner, handlers, _, submissions) = summary_actor(port)
        let reply = process.new_subject()
        process.send(owner, runtime_beam.Summarize(reply))
        process.receive(submissions, 1000) |> expect.to_be_ok
        let proposals = case local_first {
          True -> [
            summary_proposal(Some("local"), 1),
            summary_proposal(peer, 2),
          ]
          False -> [summary_proposal(peer, 1)]
        }
        handlers.on_event("op", frame.encode_operation_event(proposals))
        let peer_sequence = case local_first {
          True -> 2
          False -> 1
        }
        handlers.on_event(
          "op",
          frame.encode_operation_event([
            summary_response(
              case local_first {
                True -> 3
                False -> 2
              },
              peer_sequence,
              !accepted,
            ),
          ]),
        )
        summary_pending(owner, reply)
        case local_first {
          True -> Nil
          False ->
            handlers.on_event(
              "op",
              frame.encode_operation_event([summary_proposal(Some("local"), 3)]),
            )
        }
        summary_pending(owner, reply)
        handlers.on_event(
          "op",
          frame.encode_operation_event([
            summary_response(
              4,
              case local_first {
                True -> 1
                False -> 3
              },
              accepted,
            ),
          ]),
        )
        process.receive(reply, 1000)
        |> expect.to_equal(
          Ok(case accepted {
            True -> Ok("published")
            False -> Error("rejected")
          }),
        )
        process.send(owner, runtime_beam.Shutdown)
      })
    })
  })
}

@target(erlang)
pub fn summary_ownership_reconnect_ignores_old_attempt_events_test() {
  use port <- with_summary_storage
  check_reconnected_summary(port, True)
}

@target(erlang)
pub fn summary_ownership_reconnect_ignores_old_timeout_test() {
  use port <- with_summary_storage
  check_reconnected_summary(port, False)
}

@target(erlang)
fn check_reconnected_summary(port: Int, late_proposal: Bool) {
  let #(owner, handlers, connections, submissions) = summary_actor(port)
  let old_reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(old_reply))
  process.receive(submissions, 1000) |> expect.to_be_ok
  handlers.on_close("reconnect")
  process.receive(old_reply, 1000) |> expect.to_be_ok |> expect.to_be_error
  let assert Ok(current) = process.receive(connections, 1000)
  current.on_ready(
    runtime_beam.TransportHandle(
      push: fn(event, payload) {
        case event {
          "submitOp" -> process.send(submissions, payload)
          _ -> Nil
        }
        Ok(Nil)
      },
      close: fn() { Nil },
      drop: fn() { Nil },
    ),
  )
  current.on_event("connect_document_success", summary_connected("new", 0))
  runtime_beam.await_ready(owner) |> expect.to_equal(Ok(Nil))
  let reply = process.new_subject()
  process.send(owner, runtime_beam.Summarize(reply))
  process.receive(submissions, 1000) |> expect.to_be_ok
  case late_proposal {
    True ->
      current.on_event(
        "op",
        frame.encode_operation_event([
          summary_proposal(Some("new"), 1),
          summary_proposal(Some("local"), 2),
          summary_response(3, 2, True),
        ]),
      )
    False -> process.send(owner, runtime_beam.SummaryTimedOut(1))
  }
  summary_pending(owner, reply)
  current.on_event(
    "op",
    frame.encode_operation_event(case late_proposal {
      True -> [summary_response(4, 1, False)]
      False -> [
        summary_proposal(Some("new"), 1),
        summary_response(2, 1, False),
      ]
    }),
  )
  process.receive(reply, 1000) |> expect.to_equal(Ok(Error("rejected")))
  process.send(owner, runtime_beam.Shutdown)
}
