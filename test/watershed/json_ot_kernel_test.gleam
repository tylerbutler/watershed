//// Focused unit tests for `json_ot_kernel` covering the single-in-flight
//// lifecycle: local submit → ack, remote apply on a fresh document, the
//// concurrent same-index insert that must converge via `side`, and buffer
//// release on ack.

import gleam/list
import gleam/option.{None, Some}
import test_support/expect
import watershed/json_ot.{type JsonValue, Index, Key, VArray, VObject, VString}
import watershed/json_ot_kernel.{JsonOtWireOperation} as kernel
import watershed/ot_client

fn array(items: List(JsonValue)) -> JsonValue {
  VArray(items)
}

/// A local edit with nothing in flight is emitted as a wire operation and shows
/// up in the optimistic view immediately; acking it settles `sequenced`.
pub fn local_edit_then_ack_test() -> Nil {
  let state = kernel.from_value(array([]))
  let operation = [json_ot.list_insert([Index(0)], VString("a"))]

  let assert Ok(#(state, sent, _events)) = kernel.submit(state, operation, 0)
  sent |> expect.to_equal(Some(JsonOtWireOperation(0, operation)))
  let assert Ok(view) = kernel.view(state)
  view |> expect.to_equal(array([VString("a")]))
  state.sequenced |> expect.to_equal(array([]))

  let assert Ok(#(state, _events)) =
    kernel.ack_local(state, JsonOtWireOperation(0, operation), 1, 0)
  let #(state, released) = kernel.take_outbound(state)
  released |> expect.to_equal(None)
  state.sequenced |> expect.to_equal(array([VString("a")]))
  ot_client.in_flight(state.pending) |> expect.to_equal(Error(Nil))
}

/// A remote operation on a fresh document applies straight to `sequenced`.
pub fn apply_remote_on_empty_test() -> Nil {
  let state = kernel.from_value(VObject([]))
  let operation = [json_ot.object_insert([Key("x")], VString("y"))]

  let assert Ok(#(state, _events)) =
    kernel.apply_remote(state, JsonOtWireOperation(0, operation), 1, -1)
  state.sequenced |> expect.to_equal(VObject([#("x", VString("y"))]))
}

/// Two clients concurrently insert at list index 0 against the same empty
/// document. `side` comes from the sequence order, so both replicas put the
/// insert that sequenced first in front, and they converge.
pub fn concurrent_same_index_insert_converges_test() -> Nil {
  let document = array([])
  let op0 = [json_ot.list_insert([Index(0)], VString("a"))]
  let op1 = [json_ot.list_insert([Index(0)], VString("b"))]

  let c0 = kernel.from_value(document)
  let assert Ok(#(c0, _, _)) = kernel.submit(c0, op0, 0)
  let assert Ok(#(c0, _)) =
    kernel.ack_local(c0, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c0, _)) =
    kernel.apply_remote(c0, JsonOtWireOperation(0, op1), 2, -1)

  let c1 = kernel.from_value(document)
  let assert Ok(#(c1, _, _)) = kernel.submit(c1, op1, 0)
  let assert Ok(#(c1, _)) =
    kernel.apply_remote(c1, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c1, _)) =
    kernel.ack_local(c1, JsonOtWireOperation(0, op1), 2, -1)

  c0.sequenced |> expect.to_equal(c1.sequenced)
  c0.sequenced |> expect.to_equal(array([VString("a"), VString("b")]))
}

/// Two clients replace the same key against the same base document. The
/// replacement that sequenced first survives at both replicas.
///
/// The tie-break came from the client id of the author before. A reconnect
/// gives a client a new id, so the author of an operation rebased its own
/// pending operation under one id while every other replica transformed that
/// same operation under the new id. The two replicas then gave the pair
/// opposite sides, and the document forked. `side` now comes from the sequence
/// order, which every replica reads in the same way.
pub fn concurrent_same_path_replace_converges_test() -> Nil {
  let document = VObject([#("title", VString("x"))])
  let op0 = [json_ot.object_replace([Key("title")], VString("x"), VString("a"))]
  let op1 = [json_ot.object_replace([Key("title")], VString("x"), VString("b"))]

  let c0 = kernel.from_value(document)
  let assert Ok(#(c0, _, _)) = kernel.submit(c0, op0, 0)
  let assert Ok(#(c0, _)) =
    kernel.ack_local(c0, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c0, _)) =
    kernel.apply_remote(c0, JsonOtWireOperation(0, op1), 2, -1)

  let c1 = kernel.from_value(document)
  let assert Ok(#(c1, _, _)) = kernel.submit(c1, op1, 0)
  let assert Ok(#(c1, _)) =
    kernel.apply_remote(c1, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c1, _)) =
    kernel.ack_local(c1, JsonOtWireOperation(0, op1), 2, -1)

  c0.sequenced |> expect.to_equal(c1.sequenced)
  c0.sequenced |> expect.to_equal(VObject([#("title", VString("a"))]))
  kernel.view(c0) |> expect.to_equal(kernel.view(c1))
}

/// A second local edit while one is in flight is buffered (nothing sent), then
/// released as the next wire operation when the first is acked.
pub fn buffer_release_on_ack_test() -> Nil {
  let state = kernel.from_value(array([]))
  let operation_a = [json_ot.list_insert([Index(0)], VString("a"))]
  let operation_b = [json_ot.list_insert([Index(1)], VString("b"))]

  let assert Ok(#(state, sent_a, _)) = kernel.submit(state, operation_a, 0)
  sent_a |> expect.to_equal(Some(JsonOtWireOperation(0, operation_a)))

  let assert Ok(#(state, sent_b, _)) = kernel.submit(state, operation_b, 0)
  sent_b |> expect.to_equal(None)
  ot_client.buffered(state.pending) |> expect.to_equal(Ok(operation_b))

  let assert Ok(#(state, _events)) =
    kernel.ack_local(state, JsonOtWireOperation(0, operation_a), 1, -1)
  let #(state, released) = kernel.take_outbound(state)
  released |> expect.to_equal(Some(JsonOtWireOperation(1, operation_b)))
  ot_client.in_flight(state.pending) |> expect.to_equal(Ok(operation_b))
  ot_client.buffered(state.pending) |> expect.to_equal(Error(Nil))
  state.sequenced |> expect.to_equal(array([VString("a")]))

  let assert Ok(view) = kernel.view(state)
  view |> expect.to_equal(array([VString("a"), VString("b")]))
}

pub fn issue32_remote_events_use_visible_pending_path_test() -> Nil {
  let state = kernel.from_value(array([VString("a"), VString("b")]))
  let #(state, _, _) =
    kernel.submit(
      state,
      [
        json_ot.list_insert([Index(0)], VString("local")),
      ],
      0,
    )
    |> expect.to_be_ok()
  let remote = [json_ot.list_replace([Index(1)], VString("b"), VString("B"))]
  let #(state, events) =
    kernel.apply_remote(state, JsonOtWireOperation(0, remote), 1, 0)
    |> expect.to_be_ok()
  events |> expect.to_equal([kernel.DocumentChanged([Index(2)], False)])
  kernel.view(state)
  |> expect.to_equal(Ok(array([VString("local"), VString("a"), VString("B")])))
  state.sequenced |> expect.to_equal(array([VString("a"), VString("B")]))
}

pub fn issue32_remote_events_include_buffered_path_shift_test() -> Nil {
  let state = kernel.from_value(array([VString("a"), VString("b")]))
  let #(state, _, _) =
    kernel.submit(
      state,
      [
        json_ot.list_insert([Index(0)], VString("first")),
      ],
      0,
    )
    |> expect.to_be_ok()
  let #(state, _, _) =
    kernel.submit(
      state,
      [
        json_ot.list_insert([Index(0)], VString("buffered")),
      ],
      0,
    )
    |> expect.to_be_ok()
  let remote = [json_ot.list_replace([Index(1)], VString("b"), VString("B"))]
  let #(state, events) =
    kernel.apply_remote(state, JsonOtWireOperation(0, remote), 1, 0)
    |> expect.to_be_ok()
  events |> expect.to_equal([kernel.DocumentChanged([Index(3)], False)])
  kernel.view(state)
  |> expect.to_equal(
    Ok(
      array([
        VString("buffered"),
        VString("first"),
        VString("a"),
        VString("B"),
      ]),
    ),
  )
}

pub fn issue32_remote_events_omit_locally_deleted_paths_test() -> Nil {
  let state = kernel.from_value(VObject([#("x", VString("old"))]))
  let #(state, _, _) =
    kernel.submit(state, [json_ot.object_delete([Key("x")], VString("old"))], 0)
    |> expect.to_be_ok()
  let remote = [
    json_ot.subtype_component(
      [Key("x")],
      "text0",
      VArray([
        VObject([
          #("i", VString("new")),
          #("p", json_ot.VNumber(json_ot.NInt(0))),
        ]),
      ]),
    ),
  ]
  let #(state, events) =
    kernel.apply_remote(state, JsonOtWireOperation(0, remote), 1, 0)
    |> expect.to_be_ok()
  events |> expect.to_equal([])
  kernel.view(state) |> expect.to_equal(Ok(VObject([])))
}

pub fn issue32_rejects_unsupported_retained_history_before_gc_test() -> Nil {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([], json_ot.VNumber(json_ot.NInt(0))),
      object_insert: None,
      na: Some(json_ot.NInt(0)),
    )
  let state =
    kernel.JsonOtState(..kernel.from_value(VObject([])), log: [
      ot_client.LogEntry(1, [component]),
    ])
  kernel.apply_remote(state, JsonOtWireOperation(1, []), 2, 2)
  |> expect.to_equal(Error(kernel.UnsupportedHistory("na")))
  state.log |> expect.to_equal([ot_client.LogEntry(1, [component])])
}

pub fn issue32_fix1_concurrent_numeric_replacements_follow_either_sequence_order_test() -> Nil {
  list.each([#(3, 4), #(4, 3)], fn(order) {
    let #(first, second) = order
    let initial = VObject([#("n", json_ot.VNumber(json_ot.NInt(0)))])
    let operation_a = [
      json_ot.object_replace(
        [Key("n")],
        json_ot.VNumber(json_ot.NInt(0)),
        json_ot.VNumber(json_ot.NInt(first)),
      ),
    ]
    let operation_b = [
      json_ot.object_replace(
        [Key("n")],
        json_ot.VNumber(json_ot.NInt(0)),
        json_ot.VNumber(json_ot.NInt(second)),
      ),
    ]
    let assert #(a, Some(sent_a), _) =
      kernel.submit(kernel.from_value(initial), operation_a, 0)
      |> expect.to_be_ok()
    let assert #(b, Some(sent_b), _) =
      kernel.submit(kernel.from_value(initial), operation_b, 0)
      |> expect.to_be_ok()
    sent_a.reference_sequence_number |> expect.to_equal(0)
    sent_b.reference_sequence_number |> expect.to_equal(0)
    let #(a, _) = kernel.ack_local(a, sent_a, 1, 0) |> expect.to_be_ok()
    let #(b, _) = kernel.apply_remote(b, sent_a, 1, 0) |> expect.to_be_ok()
    let #(a, _) = kernel.apply_remote(a, sent_b, 2, 0) |> expect.to_be_ok()
    let #(b, _) = kernel.ack_local(b, sent_b, 2, 0) |> expect.to_be_ok()
    let expected = Ok(VObject([#("n", json_ot.VNumber(json_ot.NInt(first)))]))
    kernel.view(a) |> expect.to_equal(expected)
    kernel.view(b) |> expect.to_equal(expected)
  })
}
