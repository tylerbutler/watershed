//// Focused p2p tests for `watershed_lustre/textarea`.
////
//// The textarea's `Msg` stays opaque, so these tests exercise the p2p path
//// through the component's real effect boundary: subscribe with `init_crdt`,
//// capture the dispatched opaque messages, feed them back through
//// `textarea.update`, and assert on the public accessors.

import gleam/int
import gleam/javascript/promise.{type Promise}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}

import lustre
import lustre/dev/query
import lustre/dev/simulate
import lustre/effect.{type Effect}

import watershed
import watershed/crdt_js.{type CrdtDocument}
import watershed/p2p
import watershed/p2p_transport_js.{type Signaling, Roster, Signaling}
import watershed/schema
import watershed/sluice_js
import watershed/transport_js.{type Cell}

import watershed_lustre/textarea

fn send(
  model: textarea.Editor(channel),
  name: String,
  value: String,
  start: Int,
  end: Int,
) -> textarea.Editor(channel) {
  send_event(model, name, value, start, end, [])
}

fn send_event(
  model: textarea.Editor(channel),
  name: String,
  value: String,
  start: Int,
  end: Int,
  metadata: List(#(String, Json)),
) -> textarea.Editor(channel) {
  let simulation =
    lustre.simple(fn(_) { None }, fn(_, message) { Some(message) }, fn(_) {
      textarea.view(model, [])
    })
    |> simulate.start(Nil)
    |> simulate.event(on: query.element(query.tag("textarea")), name:, data: [
      #(
        "target",
        json.object([
          #("value", json.string(value)),
          #("selectionStart", json.int(int.min(start, end))),
          #("selectionEnd", json.int(int.max(start, end))),
          #(
            "selectionDirection",
            json.string(case start > end {
              True -> "backward"
              False -> "forward"
            }),
          ),
        ]),
      ),
      ..metadata
    ])
  let assert Some(message) = simulate.model(simulation)
  let #(model, _) = textarea.update(model, message)
  model
}

fn solo_signaling() -> Signaling {
  Signaling(
    join: fn(room, peer, on_signal) {
      on_signal(Roster([]))
      Ok(p2p_transport_js.signaling_session(room: room, peer_id: peer))
    },
    send: fn(_session, _to, _payload) { Nil },
    leave: fn(_session) { Nil },
  )
}

fn text_document() -> CrdtDocument(schema.TextCrdtChannel) {
  let assert Ok(document) =
    crdt_js.new_document(crdt_js.config(
      room_id: "textarea-p2p-test",
      replica_label: "tab",
      compatibility_tag: "textarea-p2p/v1",
      root: p2p.text_crdt_root(),
      signaling: solo_signaling(),
    ))
  document
}

fn run(
  effect_to_run: Effect(textarea.Msg),
  sink: Cell(List(textarea.Msg)),
) -> Nil {
  effect.perform(
    effect_to_run,
    fn(msg) {
      transport_js.set_cell(sink, [msg, ..transport_js.get_cell(sink)])
    },
    fn(_name, _json) { Nil },
    fn(_selector) { Nil },
    fn() { panic as "root action is unused by textarea tests" },
    fn(_name, _json) { Nil },
    fn(_name, _decoder) { Nil },
    fn(_name) { Nil },
  )
}

fn new_sink() -> Cell(List(textarea.Msg)) {
  transport_js.new_cell([])
}

fn messages(sink: Cell(List(textarea.Msg))) -> List(textarea.Msg) {
  list.reverse(transport_js.get_cell(sink))
}

fn clear(sink: Cell(List(textarea.Msg))) -> Nil {
  transport_js.set_cell(sink, [])
}

fn drain(
  model: textarea.Editor(channel),
  sink: Cell(List(textarea.Msg)),
) -> textarea.Editor(channel) {
  let next =
    list.fold(messages(sink), model, fn(model, msg) {
      let #(updated, _effect) = textarea.update(model, msg)
      updated
    })

  clear(sink)
  next
}

fn flush() -> Promise(Nil) {
  promise.wait(0)
}

pub fn init_crdt_snapshots_existing_text_and_exposes_a_typed_handle_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "hello")

  let #(model, _effect) = textarea.init_crdt(handle)

  assert textarea.value(model) == "hello"
  assert textarea.length(model) == 5
  let assert Ok(value) = crdt_js.text_crdt_value(textarea.channel(model))
  assert value == "hello"
}

pub fn init_crdt_subscribes_and_replays_text_events_test() -> Promise(Nil) {
  let document = text_document()
  let handle = crdt_js.root(document)
  let #(model, subscribed) = textarea.init_crdt(handle)
  let sink = new_sink()

  run(subscribed, sink)
  let assert [] = messages(sink)

  use _ <- promise.await(flush())
  let model = drain(model, sink)

  let assert Ok(Nil) = crdt_js.text_crdt_append(textarea.channel(model), "p2p")
  let assert [] = messages(sink)

  use _ <- promise.await(flush())
  let model = drain(model, sink)

  assert textarea.value(model) == "p2p"
  assert textarea.length(model) == 3
  assert textarea.error(model) == None

  promise.resolve(Nil)
}

pub fn repeated_insertions_keep_the_actual_edit_site_test() -> Nil {
  list.each([#(0, 1, 2), #(1, 2, 1)], fn(case_) {
    let #(site, caret, expected_anchor) = case_
    let document = text_document()
    let handle = crdt_js.root(document)
    let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "aaa")
    let assert Ok(witness) =
      crdt_js.text_crdt_anchor_at(handle, 1, watershed.bias_after)
    let #(model, _) = textarea.init_crdt(handle)
    let model = send(model, "select", "aaa", site, site)
    let model = send(model, "input", "aaaa", caret, caret)

    assert textarea.value(model) == "aaaa"
    assert crdt_js.text_crdt_resolve_anchor(handle, witness)
      == Ok(expected_anchor)
    assert textarea.error(model) == None
  })
}

pub fn sequenced_controller_preserves_edit_identity_and_stale_composition_input_test() -> Nil {
  let rig = sluice_js.start(tenant: "default", document: "textarea-baseline")
  let document = sluice_js.connect(rig, "writer")
  sluice_js.settle(rig)
  let assert Ok(handle) = watershed.create_text_crdt(document)
  let assert Ok(Nil) = watershed.text_crdt_insert(handle, 0, "aaa")
  let assert Ok(witness) =
    watershed.text_crdt_anchor_at(handle, 1, watershed.bias_after)
  let #(model, _) = textarea.init(handle)
  let model = send(model, "select", "aaa", 0, 0)
  let model = send(model, "input", "aaaa", 1, 1)
  assert watershed.text_crdt_resolve_anchor(handle, witness) == Ok(2)

  let model = send(model, "compositionstart", "aaaa", 4, 4)
  let assert Ok(Nil) = watershed.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "aaaa拼", 5, 5)
  let model = send(model, "input", "aaaa拼音", 6, 6)

  assert textarea.value(model) == "Xaaaa拼音"
  assert textarea.selection(model) == Some(#(7, 7))
  assert textarea.error(model) == None
  watershed.close(document)
}

pub fn repeated_selection_replacement_targets_selected_elements_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "aaaa")
  let assert Ok(witness) =
    crdt_js.text_crdt_anchor_at(handle, 3, watershed.bias_before)
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "select", "aaaa", 1, 3)
  let model = send(model, "input", "aaa", 2, 2)

  assert textarea.value(model) == "aaa"
  assert crdt_js.text_crdt_resolve_anchor(handle, witness) == Ok(2)
}

pub fn nonmatching_composition_followup_keeps_remote_text_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "ab", 2, 2)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "ab拼", 3, 3)
  assert textarea.value(model) == "Xab拼"
  let model = send(model, "input", "ab拼音", 4, 4)

  assert textarea.value(model) == "Xab拼音"
  assert textarea.selection(model) == option.Some(#(5, 5))
  assert textarea.error(model) == None
}

pub fn repeated_deletion_preserves_the_unselected_elements_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "aaaa")
  let assert Ok(witness) =
    crdt_js.text_crdt_anchor_at(handle, 2, watershed.bias_after)
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "select", "aaaa", 1, 1)
  let model = send(model, "input", "aaa", 0, 0)

  assert textarea.value(model) == "aaa"
  assert crdt_js.text_crdt_resolve_anchor(handle, witness) == Ok(1)
}

pub fn duplicate_composition_start_keeps_the_original_baseline_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "ab", 2, 2)
  let model = send(model, "input", "ab拼", 3, 3)
  let model = send(model, "compositionstart", "ab拼", 3, 3)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "ab拼音", 4, 4)

  assert textarea.value(model) == "Xab拼音"
}

pub fn composition_echo_and_duplicate_end_do_not_repeat_the_edit_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "ab", 2, 2)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "ab拼", 3, 3)
  let model = send(model, "input", "ab拼", 3, 3)
  let model = send(model, "compositionend", "ab拼", 3, 3)

  assert textarea.value(model) == "Xab拼"
}

pub fn emoji_followup_selection_replacement_keeps_remote_prefix_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "🌊aa")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "🌊aa", 4, 4)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "🌊aa拼", 5, 5)
  let model = send(model, "select", "🌊aa拼", 2, 4)
  let model = send(model, "input", "🌊音拼", 3, 3)

  assert textarea.value(model) == "X🌊音拼"
}

pub fn two_peers_keep_remote_text_through_composition_followup_test() -> Promise(
  Nil,
) {
  let a = text_document()
  let b = text_document()
  let assert Ok(Nil) = crdt_js.text_crdt_append(crdt_js.root(a), "ab")
  let assert Ok(seed) = crdt_js.export_snapshot(a)
  let assert Ok(_) = crdt_js.merge_snapshot(b, seed)
  let #(editor_a, subscribed_a) = textarea.init_crdt(crdt_js.root(a))
  let #(editor_b, subscribed_b) = textarea.init_crdt(crdt_js.root(b))
  let sink_a = new_sink()
  let sink_b = new_sink()
  run(subscribed_a, sink_a)
  run(subscribed_b, sink_b)
  use _ <- promise.await(flush())
  let editor_a = drain(editor_a, sink_a)
  let editor_b = drain(editor_b, sink_b)

  let editor_a = send(editor_a, "compositionstart", "ab", 2, 2)
  let editor_b = send(editor_b, "input", "Xab", 1, 1)
  assert textarea.value(editor_b) == "Xab"
  let assert Ok(remote) = crdt_js.export_snapshot(b)
  let assert Ok(_) = crdt_js.merge_snapshot(a, remote)
  use _ <- promise.await(flush())
  let editor_a = drain(editor_a, sink_a)
  assert textarea.value(editor_a) == "Xab"

  let editor_a = send(editor_a, "compositionend", "ab拼", 3, 3)
  let editor_a = send(editor_a, "input", "ab拼音", 4, 4)
  assert textarea.value(editor_a) == "Xab拼音"
  let assert Ok(local) = crdt_js.export_snapshot(a)
  let assert Ok(_) = crdt_js.merge_snapshot(b, local)
  use _ <- promise.await(flush())
  let editor_b = drain(editor_b, sink_b)
  assert textarea.value(editor_b) == "Xab拼音"
  assert crdt_js.text_crdt_value(crdt_js.root(a))
    == crdt_js.text_crdt_value(crdt_js.root(b))
  promise.resolve(Nil)
}

pub fn beforeinput_attributes_forward_and_backward_deletions_test() -> Nil {
  list.each(
    [
      #("deleteContentBackward", 1, 0, 1, 0),
      #("deleteContentBackward", 1, -1, 1, 0),
      #("deleteContentForward", 1, 1, 2, 1),
    ],
    fn(case_) {
      let #(input_type, caret, after, witness_index, expected) = case_
      let document = text_document()
      let handle = crdt_js.root(document)
      let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "aaa")
      let assert Ok(witness) =
        crdt_js.text_crdt_anchor_at(
          handle,
          witness_index,
          watershed.bias_before,
        )
      let #(model, _) = textarea.init_crdt(handle)
      let model =
        send_event(model, "beforeinput", "aaa", caret, caret, [
          #("inputType", json.string(input_type)),
        ])
      let model = send(model, "input", "aa", after, after)
      assert textarea.value(model) == "aa"
      assert crdt_js.text_crdt_resolve_anchor(handle, witness) == Ok(expected)
    },
  )
}

pub fn beforeinput_reversed_selection_replaces_the_full_repeated_span_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "🌊aaaa")
  let assert Ok(witness) =
    crdt_js.text_crdt_anchor_at(handle, 4, watershed.bias_before)
  let #(model, _) = textarea.init_crdt(handle)
  let model =
    send_event(model, "beforeinput", "🌊aaaa", 5, 3, [
      #("inputType", json.string("insertReplacementText")),
    ])
  let model = send(model, "input", "🌊aaa", 4, 4)

  assert textarea.value(model) == "🌊aaa"
  assert crdt_js.text_crdt_resolve_anchor(handle, witness) == Ok(3)
}

pub fn beforeinput_acknowledges_live_value_before_an_intentional_remote_deletion_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "ab", 2, 2)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "ab拼", 3, 3)
  let model =
    send_event(model, "beforeinput", "Xab拼", 0, 1, [
      #("inputType", json.string("deleteContentForward")),
    ])
  let model = send(model, "input", "ab拼", 0, 0)

  assert textarea.value(model) == "ab拼"
  assert textarea.error(model) == None
}

pub fn missing_composition_events_use_native_input_flags_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "select", "ab", 2, 2)
  let model =
    send_event(model, "input", "ab拼", 3, 3, [
      #("isComposing", json.bool(True)),
    ])
  assert textarea.value(model) == "ab"
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model =
    send_event(model, "input", "ab拼音", 4, 4, [
      #("isComposing", json.bool(False)),
    ])
  let model = send(model, "compositionend", "ab拼音", 4, 4)

  assert textarea.value(model) == "Xab拼音"
}

pub fn unidentified_stale_input_is_retained_and_can_be_reentered_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "ab", 2, 2)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 0, "X")
  let model = send(model, "compositionend", "ab拼", 3, 3)
  let model = send(model, "input", "ac拼", 2, 2)

  assert textarea.value(model) == "Xab拼"
  let assert Some(_) = textarea.error(model)
  assert textarea.rejected_value(model) == Some("ac拼")

  let model =
    send_event(model, "beforeinput", "Xab拼", 2, 3, [
      #("inputType", json.string("insertReplacementText")),
    ])
  let model = send(model, "input", "Xac拼", 3, 3)
  assert textarea.value(model) == "Xac拼"
  assert textarea.rejected_value(model) == None
  assert textarea.error(model) == None
}

pub fn unknown_browser_baseline_preserves_the_document_and_recovery_text_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "ab")
  let #(model, _) = textarea.init_crdt(handle)
  let model =
    send_event(model, "beforeinput", "unknown", 7, 7, [
      #("inputType", json.string("insertText")),
    ])
  let model = send(model, "input", "unknown!", 8, 8)

  assert textarea.value(model) == "ab"
  let assert Some(_) = textarea.error(model)
  assert textarea.rejected_value(model) == Some("unknown!")
}

pub fn composition_selection_still_replaces_concurrent_interior_edits_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "abcd")
  let #(model, _) = textarea.init_crdt(handle)
  let model = send(model, "compositionstart", "abcd", 1, 3)
  let assert Ok(Nil) = crdt_js.text_crdt_insert(handle, 2, "X")
  let model = send(model, "compositionend", "a拼d", 2, 2)

  assert textarea.value(model) == "a拼d"
}

pub fn combining_input_replaces_the_cluster_without_replacing_its_neighbour_test() -> Nil {
  let document = text_document()
  let handle = crdt_js.root(document)
  let assert Ok(Nil) = crdt_js.text_crdt_append(handle, "aeb")
  let assert Ok(witness) =
    crdt_js.text_crdt_anchor_at(handle, 2, watershed.bias_before)
  let #(model, _) = textarea.init_crdt(handle)
  let model =
    send_event(model, "beforeinput", "aeb", 2, 2, [
      #("inputType", json.string("insertText")),
    ])
  let model = send(model, "input", "ae\u{301}b", 3, 3)

  assert textarea.value(model) == "ae\u{301}b"
  assert crdt_js.text_crdt_resolve_anchor(handle, witness) == Ok(2)
}
