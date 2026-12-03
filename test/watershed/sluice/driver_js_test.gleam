//// Ungated convergence tests driving real `watershed` documents against the
//// in-memory `sluice_js` on the JavaScript target (plan HM4). Proof that a
//// browser-shaped app converges deterministically with no server — and that
//// watershed's own suite can exercise the JS runtime without the optional
//// `phoenix` peer dep, since the sluice injects its own transport.

@internal
pub const compilation_target = "javascript"

@target(javascript)
import gleam/json
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{None, Some}
@target(javascript)
import gleam/result
@target(javascript)
import gleam/string
@target(javascript)
import test_support/expect

@target(javascript)
import watershed
@target(javascript)
import watershed/client_id
@target(javascript)
import watershed/fifo_work_queue_kernel
@target(javascript)
import watershed/pact_map_kernel
@target(javascript)
import watershed/rich_text_ot
@target(javascript)
import watershed/runtime
@target(javascript)
import watershed/runtime_core
@target(javascript)
import watershed/schema
@target(javascript)
import watershed/sequence_crdt_kernel
@target(javascript)
import watershed/sluice_js
@target(javascript)
import watershed/summary_policy
@target(javascript)
import watershed/text_crdt_kernel
@target(javascript)
import watershed/transport_js
@target(javascript)
import watershed/tree/facade_fixture
@target(javascript)
import watershed/tree/runtime_fixture
@target(javascript)
import watershed/tree/types

@target(javascript)
type SequenceFields

@target(javascript)
type TextFields

@target(javascript)
fn same_entries(
  a: List(#(String, json.Json)),
  b: List(#(String, json.Json)),
) -> Bool {
  normalize(a) == normalize(b)
}

@target(javascript)
fn normalize(entries: List(#(String, json.Json))) -> List(#(String, String)) {
  entries
  |> list.map(fn(entry) { #(entry.0, json.to_string(entry.1)) })
  |> list.sort(fn(x, y) { string.compare(x.0, y.0) })
}

@target(javascript)
fn rich_text_ot_document(raw: String) -> rich_text_ot.Document {
  let assert Ok(document) = rich_text_ot.parse_document(raw)
  document
}

@target(javascript)
fn rich_text_ot_delta(raw: String) -> rich_text_ot.Delta {
  let assert Ok(delta) = rich_text_ot.parse_delta(raw)
  delta
}

@target(javascript)
pub fn seeded_shared_tree_clients_converge_test() -> Nil {
  let input =
    runtime_fixture.routed_array_seed_input(
      "rootArray",
      types.ArrayValue("org.watershed.shared-tree.m3.Items", [
        types.StringValue("survey"),
        types.StringValue("review"),
      ]),
    )
    |> expect.to_be_ok()
  let seed = runtime_core.bootstrap_seed(input) |> expect.to_be_ok()
  let assert [tree_view] = input.tree_views

  let sluice =
    sluice_js.start(tenant: "default", document: "seeded-shared-tree-js")
  let document_a = sluice_js.connect_seeded(sluice, "user-a", seed)
  let document_b = sluice_js.connect_seeded(sluice, "user-b", seed)
  sluice_js.settle(sluice)

  let root_a = watershed.resolve_root(document_a) |> expect.to_be_ok()
  let root_b = watershed.resolve_root(document_b) |> expect.to_be_ok()
  let tree_a =
    watershed.get(root_a, "tree")
    |> expect.to_be_ok()
    |> facade_fixture.resolve(document_a, _, tree_view.view)
    |> expect.to_be_ok()
  let tree_b =
    watershed.get(root_b, "tree")
    |> expect.to_be_ok()
    |> facade_fixture.resolve(document_b, _, tree_view.view)
    |> expect.to_be_ok()

  facade_fixture.array_insert(tree_a, [], 2, [
    types.StringValue("publish"),
  ])
  |> expect.to_equal(Ok(Nil))
  sluice_js.settle(sluice)

  let expected = [
    types.StringValue("survey"),
    types.StringValue("review"),
    types.StringValue("publish"),
  ]
  facade_fixture.array_values(tree_a, [])
  |> expect.to_equal(Ok(expected))
  facade_fixture.array_values(tree_b, [])
  |> expect.to_equal(Ok(expected))

  let document_c = sluice_js.connect_seeded(sluice, "user-c", seed)
  sluice_js.settle(sluice)
  let root_c = watershed.resolve_root(document_c) |> expect.to_be_ok()
  let tree_c =
    watershed.get(root_c, "tree")
    |> expect.to_be_ok()
    |> facade_fixture.resolve(document_c, _, tree_view.view)
    |> expect.to_be_ok()
  facade_fixture.array_values(tree_c, [])
  |> expect.to_equal(Ok(expected))
}

@target(javascript)
pub fn map_lww_converges_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "map-lww-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let map_a = watershed.root(document_a)
  let map_b = watershed.root(document_b)

  watershed.set(map_a, "die", json.int(4))
  watershed.set(map_b, "color", json.string("blue"))
  watershed.set(map_a, "shared", json.string("from-a"))
  watershed.set(map_b, "shared", json.string("from-b"))
  watershed.delete(map_a, "die")
  watershed.set(map_a, "die", json.int(6))
  sluice_js.settle(sluice)

  watershed.get(map_a, "die") |> expect.to_equal(Ok(json.int(6)))
  watershed.get(map_b, "die") |> expect.to_equal(Ok(json.int(6)))
  watershed.get(map_b, "color")
  |> expect.to_equal(Ok(json.string("blue")))
  watershed.get(map_a, "shared")
  |> expect.to_equal(watershed.get(map_b, "shared"))
  same_entries(watershed.entries(map_a), watershed.entries(map_b))
  |> expect.to_be_true()

  // Late joiner replays history and lands on the same map.
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)
  let map_c = watershed.root(document_c)
  same_entries(watershed.entries(map_c), watershed.entries(map_a))
  |> expect.to_be_true()
}

@target(javascript)
pub fn diagnostics_track_pending_and_sequenced_operations_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "diagnostics-js")
  let document = sluice_js.connect(sluice, "user-a")

  let connecting = watershed.diagnostics(document)
  connecting.phase |> expect.to_equal("connecting")
  connecting.synced |> expect.to_be_false()

  sluice_js.settle(sluice)
  let ready = watershed.diagnostics(document)
  ready.phase |> expect.to_equal("ready")
  // SN 1 is the client's own sequenced join.
  ready.last_seen_sequence_number |> expect.to_equal(Some(1))
  ready.next_client_sequence_number |> expect.to_equal(Some(1))
  ready.in_flight_count |> expect.to_equal(0)
  ready.buffered_out_of_order_count |> expect.to_equal(0)
  ready.synced |> expect.to_be_true()

  watershed.set(watershed.root(document), "k", json.int(1))
  let pending = watershed.diagnostics(document)
  pending.last_seen_sequence_number |> expect.to_equal(Some(1))
  pending.next_client_sequence_number |> expect.to_equal(Some(2))
  pending.in_flight_count |> expect.to_equal(1)
  pending.synced |> expect.to_be_false()

  sluice_js.settle(sluice)
  let sequenced = watershed.diagnostics(document)
  sequenced.last_seen_sequence_number |> expect.to_equal(Some(2))
  sequenced.in_flight_count |> expect.to_equal(0)
  sequenced.synced |> expect.to_be_true()
}

@target(javascript)
pub fn pause_holds_delivery_until_resume_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "pause-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  // Hold B, then let A author an edit.
  sluice_js.pause(sluice, document_b)
  watershed.set(watershed.root(document_a), "k", json.string("v"))
  sluice_js.settle(sluice)

  // A sees its own edit; B is held and sees nothing yet.
  watershed.get(watershed.root(document_a), "k")
  |> expect.to_equal(Ok(json.string("v")))
  watershed.get(watershed.root(document_b), "k") |> expect.to_equal(Error(Nil))

  // Releasing B delivers the held operation.
  sluice_js.resume(sluice, document_b)
  sluice_js.settle(sluice)
  watershed.get(watershed.root(document_b), "k")
  |> expect.to_equal(Ok(json.string("v")))
}

@target(javascript)
pub fn step_info_reports_operation_sequence_and_author_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "stepinfo-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let _document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  watershed.set(watershed.root(document_a), "k", json.int(1))

  // Drain, collecting only the operation deliveries' (sequence_number, author).
  let operations = drain_operation_meta(sluice, [])
  // The two handshakes sequenced a join apiece (SN 1 and 2), already drained by
  // `settle`. The one operation is broadcast to both clients: two operation
  // frames, SN 3.
  operations |> list.length |> expect.to_equal(2)
  list.all(operations, fn(meta) { meta.0 == 3 }) |> expect.to_be_true()
}

@target(javascript)
fn drain_operation_meta(
  sluice: sluice_js.Sluice,
  acc: List(#(Int, String)),
) -> List(#(Int, String)) {
  case sluice_js.step_info(sluice) {
    Error(Nil) -> list.reverse(acc)
    Ok(delivery) ->
      case delivery.event {
        "op" ->
          drain_operation_meta(sluice, [
            #(delivery.sequence_number, delivery.author),
            ..acc
          ])
        _ -> drain_operation_meta(sluice, acc)
      }
  }
}

@target(javascript)
pub fn sequence_subscription_narrows_local_events_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "sequence-subscription-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let assert Ok(sequence) = watershed.create_sequence_crdt(document)
  let events = transport_js.new_cell([])
  watershed.subscribe_sequence_crdt(sequence, fn(event) {
    transport_js.set_cell(events, [event])
  })
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence, 0, json.string("first"))

  transport_js.get_cell(events)
  |> expect.to_equal([
    sequence_crdt_kernel.SequenceCrdtChanged([json.string("first")]),
  ])
}

@target(javascript)
pub fn ensure_sequence_adopts_stored_field_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "ensure-sequence-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let field: schema.ChannelField(SequenceFields, schema.SequenceCrdtChannel) =
    schema.channel_field("items")
  let root_a: watershed.TypedMap(SequenceFields) =
    watershed.root_typed(document_a)
  let root_b: watershed.TypedMap(SequenceFields) =
    watershed.root_typed(document_b)
  sluice_js.settle(sluice)

  let assert Ok(sequence_a) = watershed.create_sequence_crdt(document_a)
  let assert Ok(Nil) =
    watershed.set_sequence_crdt_field(root_a, field, sequence_a)
  sluice_js.settle(sluice)

  let outcome = transport_js.new_cell(None)
  watershed.ensure_sequence_crdt(document_b, root_b, field, fn(value) {
    transport_js.set_cell(outcome, Some(value))
  })
  let assert Some(Ok(sequence_b)) = transport_js.get_cell(outcome)
  let assert Ok(Some(resolved)) =
    watershed.resolve_sequence_crdt_field(document_b, root_b, field)
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_a, 0, json.string("ensured"))
  sluice_js.settle(sluice)
  watershed.sequence_crdt_values(sequence_b)
  |> expect.to_equal(watershed.sequence_crdt_values(resolved))
}

@target(javascript)
pub fn sequence_crdt_converges_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "shared-sequence-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(sequence_a) = watershed.create_sequence_crdt(document_a)
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_a, 0, json.string("base"))
  watershed.set(
    watershed.root(document_a),
    "items",
    watershed.sequence_crdt_handle_of(sequence_a),
  )
  sluice_js.settle(sluice)

  let assert Ok(sequence_handle) =
    watershed.get(watershed.root(document_b), "items")
  let assert Ok(sequence_b) =
    watershed.resolve_sequence_crdt(document_b, sequence_handle)
  case
    watershed.resolve_sequence_crdt(
      document_b,
      watershed.handle_of(watershed.root(document_b)),
    )
  {
    Error(_) -> Nil
    Ok(_) -> panic as "expected map handle resolution to fail for SequenceCrdt"
  }

  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_a, 1, json.string("a"))
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_b, 1, json.string("b"))
  sluice_js.settle(sluice)

  watershed.sequence_crdt_values(sequence_a)
  |> expect.to_equal(watershed.sequence_crdt_values(sequence_b))

  let assert Ok(Nil) = watershed.sequence_crdt_move(sequence_a, 0, 2)
  let assert Ok(Nil) =
    watershed.sequence_crdt_replace(sequence_b, 0, json.string("B"))
  sluice_js.settle(sluice)
  watershed.sequence_crdt_values(sequence_a)
  |> expect.to_equal(watershed.sequence_crdt_values(sequence_b))

  watershed.sequence_crdt_delete(sequence_a, 99)
  |> expect.to_equal(Error("delete index 99 invalid for length 3"))
}

@target(javascript)
/// Convergence-to-equal is a weak oracle on its own: a sequence that dropped
/// every element under a concurrent move would satisfy it. The reorderable
/// playlist example (`examples/playlist_lustre`) promises that concurrent
/// reorders neither duplicate nor lose tracks, so pin that directly —
/// length preserved, no duplicates, and the racing replace still present.
pub fn concurrent_sequence_move_preserves_every_element_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "sequence-move-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(sequence_a) = watershed.create_sequence_crdt(document_a)
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_a, 0, json.string("one"))
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_a, 1, json.string("two"))
  let assert Ok(Nil) =
    watershed.sequence_crdt_insert(sequence_a, 2, json.string("three"))
  watershed.set(
    watershed.root(document_a),
    "tracks",
    watershed.sequence_crdt_handle_of(sequence_a),
  )
  sluice_js.settle(sluice)

  let assert Ok(handle) = watershed.get(watershed.root(document_b), "tracks")
  let assert Ok(sequence_b) =
    watershed.resolve_sequence_crdt(document_b, handle)
  watershed.sequence_crdt_values(sequence_b)
  |> expect.to_equal([
    json.string("one"),
    json.string("two"),
    json.string("three"),
  ])

  // A lifts the head to the tail while B rewrites a different element. Move
  // destinations are interpreted after removal, so 2 is the tail of the
  // two-element list left behind — the same arithmetic the example's ↓ button
  // uses.
  let assert Ok(Nil) = watershed.sequence_crdt_move(sequence_a, 0, 2)
  let assert Ok(Nil) =
    watershed.sequence_crdt_replace(sequence_b, 1, json.string("TWO"))
  sluice_js.settle(sluice)

  let values_a = watershed.sequence_crdt_values(sequence_a)
  let values_b = watershed.sequence_crdt_values(sequence_b)

  values_a |> expect.to_equal(values_b)
  list.length(values_a) |> expect.to_equal(3)
  list.unique(values_a) |> expect.to_equal(values_a)
  list.contains(values_a, json.string("TWO")) |> expect.to_be_true()
  list.contains(values_a, json.string("one")) |> expect.to_be_true()
  list.contains(values_a, json.string("three")) |> expect.to_be_true()
}

@target(javascript)
pub fn runtime_rich_text_ot_create_submit_and_view_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "runtime-rich-text-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let runtime = watershed.runtime_of(document)
  let assert Ok(address) = runtime.create_rich_text_ot(runtime)
  let first = rich_text_ot_delta("[{\"insert\":\"A\"}]")

  runtime.submit_rich_text_ot(runtime, address, first)
  runtime.rich_text_ot_view(runtime, address)
  |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"A\"}]")))

  runtime.submit_rich_text_ot(
    runtime,
    address,
    rich_text_ot_delta("[{\"retain\":1},{\"insert\":\"B\"}]"),
  )
  runtime.rich_text_ot_view(runtime, address)
  |> expect.to_equal(Ok(rich_text_ot_document("[{\"insert\":\"AB\"}]")))
}

// ─────────────────────────────────────────────────────────────────────────────
// Shared text
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
pub fn text_crdt_converges_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "shared-text-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(text_a) = watershed.create_text_crdt(document_a)
  let assert Ok(Nil) = watershed.text_crdt_insert(text_a, 0, "base")
  watershed.set(
    watershed.root(document_a),
    "doc",
    watershed.text_crdt_handle_of(text_a),
  )
  sluice_js.settle(sluice)

  let assert Ok(text_handle) = watershed.get(watershed.root(document_b), "doc")
  let assert Ok(text_b) = watershed.resolve_text_crdt(document_b, text_handle)
  // A map handle does not resolve as text.
  case
    watershed.resolve_text_crdt(
      document_b,
      watershed.handle_of(watershed.root(document_b)),
    )
  {
    Error(_) -> Nil
    Ok(_) -> panic as "expected map handle resolution to fail for TextCrdt"
  }
  watershed.text_crdt_value(text_b) |> expect.to_equal("base")

  // Concurrent inserts at the same index (both authors type at the gap
  // before "base" before either has seen the other's edit) still converge:
  // both replicas end up with the same string, containing both insertions.
  let assert Ok(Nil) = watershed.text_crdt_insert(text_a, 0, "A-")
  let assert Ok(Nil) = watershed.text_crdt_insert(text_b, 0, "B-")
  sluice_js.settle(sluice)

  watershed.text_crdt_value(text_a)
  |> expect.to_equal(watershed.text_crdt_value(text_b))
  let converged = watershed.text_crdt_value(text_a)
  string.contains(converged, "A-") |> expect.to_be_true()
  string.contains(converged, "B-") |> expect.to_be_true()
  string.contains(converged, "base") |> expect.to_be_true()

  // Overlapping delete-range (A) racing a replace-range (B) over intersecting
  // spans still converges deterministically once both sides have merged.
  let assert Ok(Nil) =
    watershed.text_crdt_replace_range(
      text_a,
      0,
      watershed.text_crdt_length(text_a),
      "abcdef",
    )
  sluice_js.settle(sluice)
  let assert Ok(Nil) = watershed.text_crdt_delete_range(text_a, 1, 4)
  let assert Ok(Nil) = watershed.text_crdt_replace_range(text_b, 2, 5, "XY")
  sluice_js.settle(sluice)
  watershed.text_crdt_value(text_a)
  |> expect.to_equal(watershed.text_crdt_value(text_b))

  // An append racing a concurrent insert also converges.
  let assert Ok(Nil) = watershed.text_crdt_append(text_a, "!!!")
  let assert Ok(Nil) = watershed.text_crdt_insert(text_b, 0, ">>")
  sluice_js.settle(sluice)
  watershed.text_crdt_value(text_a)
  |> expect.to_equal(watershed.text_crdt_value(text_b))

  // A late joiner replays history and lands on the same text.
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)
  let assert Ok(handle_for_c) = watershed.get(watershed.root(document_c), "doc")
  let assert Ok(text_c) = watershed.resolve_text_crdt(document_c, handle_for_c)
  watershed.text_crdt_value(text_c)
  |> expect.to_equal(watershed.text_crdt_value(text_a))
}

@target(javascript)
pub fn text_crdt_emoji_and_combining_graphemes_converge_test() -> Nil {
  // "e" + combining acute (U+0301) is one grapheme cluster, and a
  // ZWJ-joined family emoji is a single grapheme despite many codepoints —
  // both must survive concurrent edits and index math intact.
  let sluice =
    sluice_js.start(tenant: "default", document: "shared-text-emoji-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(text_a) = watershed.create_text_crdt(document_a)
  let combining_e = "e\u{0301}"
  let family =
    "👩" <> "\u{200D}" <> "👩" <> "\u{200D}" <> "👧" <> "\u{200D}" <> "👦"
  let assert Ok(Nil) =
    watershed.text_crdt_insert(text_a, 0, combining_e <> family)
  watershed.set(
    watershed.root(document_a),
    "doc",
    watershed.text_crdt_handle_of(text_a),
  )
  sluice_js.settle(sluice)

  let assert Ok(handle) = watershed.get(watershed.root(document_b), "doc")
  let assert Ok(text_b) = watershed.resolve_text_crdt(document_b, handle)
  watershed.text_crdt_length(text_b) |> expect.to_equal(2)
  watershed.text_crdt_value(text_b) |> expect.to_equal(combining_e <> family)
  watershed.text_crdt_substring(text_b, 0, 1)
  |> expect.to_equal(Ok(combining_e))
  watershed.text_crdt_substring(text_b, 1, 2) |> expect.to_equal(Ok(family))

  // Concurrent grapheme-cluster inserts between the two clusters, plus a
  // mixed-script append, converge to the same visible string on both sides.
  let assert Ok(Nil) = watershed.text_crdt_insert(text_a, 1, "🎉")
  let assert Ok(Nil) = watershed.text_crdt_append(text_b, "日д")
  sluice_js.settle(sluice)

  watershed.text_crdt_value(text_a)
  |> expect.to_equal(watershed.text_crdt_value(text_b))
  watershed.text_crdt_length(text_a) |> expect.to_equal(5)
  watershed.text_crdt_value(text_a)
  |> expect.to_equal(combining_e <> "🎉" <> family <> "日д")
}

@target(javascript)
pub fn text_crdt_invalid_bounds_return_errors_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "shared-text-invalid-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let assert Ok(text) = watershed.create_text_crdt(document)
  let assert Ok(Nil) = watershed.text_crdt_insert(text, 0, "hello")

  watershed.text_crdt_insert(text, 99, "x")
  |> expect.to_equal(Error("insert index 99 outside 0..5"))
  watershed.text_crdt_insert(text, -1, "x")
  |> expect.to_equal(Error("insert index -1 outside 0..5"))
  watershed.text_crdt_delete_range(text, 3, 1)
  |> expect.to_equal(Error("delete range 3..1 invalid for length 5"))
  watershed.text_crdt_delete_range(text, 0, 99)
  |> expect.to_equal(Error("delete range 0..99 invalid for length 5"))
  watershed.text_crdt_replace_range(text, 0, 99, "x")
  |> expect.to_equal(Error("replace range 0..99 invalid for length 5"))
  watershed.text_crdt_substring(text, 0, 99)
  |> expect.to_equal(Error("substring range 0..99 invalid for length 5"))

  // None of the rejected edits changed the text or left pending debris.
  watershed.text_crdt_value(text) |> expect.to_equal("hello")
}

@target(javascript)
pub fn text_crdt_no_operation_edits_do_not_submit_test() -> Nil {
  // No-operation edits (an empty insert/append, or a zero-length
  // delete/replace) must not submit a channel operation: subscribers see no
  // event, and a peer that never delivers anything still converges since
  // nothing was ever sent.
  let sluice =
    sluice_js.start(tenant: "default", document: "shared-text-no-op-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(text_a) = watershed.create_text_crdt(document_a)
  let assert Ok(Nil) = watershed.text_crdt_insert(text_a, 0, "hello")
  watershed.set(
    watershed.root(document_a),
    "doc",
    watershed.text_crdt_handle_of(text_a),
  )
  sluice_js.settle(sluice)

  let assert Ok(handle) = watershed.get(watershed.root(document_b), "doc")
  let assert Ok(text_b) = watershed.resolve_text_crdt(document_b, handle)

  let events = transport_js.new_cell([])
  watershed.subscribe_text_crdt(text_a, fn(event) {
    transport_js.set_cell(events, [event, ..transport_js.get_cell(events)])
  })

  // An empty insert at a valid index is a no-operation: it returns Ok(Nil),
  // fires no event, and never reaches the wire.
  watershed.text_crdt_insert(text_a, 2, "") |> expect.to_equal(Ok(Nil))
  // A zero-length delete-range/replace-range is likewise a no-operation.
  watershed.text_crdt_delete_range(text_a, 2, 2) |> expect.to_equal(Ok(Nil))
  watershed.text_crdt_replace_range(text_a, 2, 2, "")
  |> expect.to_equal(Ok(Nil))
  // Appending "" is a no-operation too.
  watershed.text_crdt_append(text_a, "") |> expect.to_equal(Ok(Nil))

  transport_js.get_cell(events) |> expect.to_equal([])
  sluice_js.settle(sluice)

  // Nothing was ever submitted, so B never saw an update and both sides
  // remain exactly "hello".
  watershed.text_crdt_value(text_a) |> expect.to_equal("hello")
  watershed.text_crdt_value(text_b) |> expect.to_equal("hello")
}

@target(javascript)
pub fn text_crdt_subscription_narrows_local_events_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "shared-text-subscription-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let assert Ok(text) = watershed.create_text_crdt(document)
  let events = transport_js.new_cell([])
  watershed.subscribe_text_crdt(text, fn(event) {
    transport_js.set_cell(events, [event])
  })
  let assert Ok(Nil) = watershed.text_crdt_insert(text, 0, "first")

  transport_js.get_cell(events)
  |> expect.to_equal([text_crdt_kernel.TextCrdtChanged("first")])
}

@target(javascript)
pub fn ensure_text_adopts_stored_field_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "ensure-text-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let field: schema.ChannelField(TextFields, schema.TextCrdtChannel) =
    schema.channel_field("body")
  let root_a: watershed.TypedMap(TextFields) = watershed.root_typed(document_a)
  let root_b: watershed.TypedMap(TextFields) = watershed.root_typed(document_b)
  sluice_js.settle(sluice)

  let assert Ok(text_a) = watershed.create_text_crdt(document_a)
  let assert Ok(Nil) = watershed.set_text_crdt_field(root_a, field, text_a)
  sluice_js.settle(sluice)

  let outcome = transport_js.new_cell(None)
  watershed.ensure_text_crdt(document_b, root_b, field, fn(value) {
    transport_js.set_cell(outcome, Some(value))
  })
  let assert Some(Ok(text_b)) = transport_js.get_cell(outcome)
  let assert Ok(Some(resolved)) =
    watershed.resolve_text_crdt_field(document_b, root_b, field)
  let assert Ok(Nil) = watershed.text_crdt_insert(text_a, 0, "ensured")
  sluice_js.settle(sluice)
  watershed.text_crdt_value(text_b)
  |> expect.to_equal(watershed.text_crdt_value(resolved))
}

// ─────────────────────────────────────────────────────────────────────────────
// Consensus quorum
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// A `PactMap` set stays pending until *every* connected client has signed off.
///
/// This needs three clients: with two, a quorum that ignores the roster
/// entirely and names only `[self, author]` is indistinguishable from a correct
/// one, because self and author *are* the whole room. The third client is the
/// one a fabricated quorum forgets, and the assertion that matters is that C's
/// agreement is required — not merely that the value eventually lands.
pub fn pact_map_pends_until_the_whole_room_signs_off_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "pact-quorum-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)

  let assert Ok(pact_a) = watershed.create_pact_map(document_a)
  watershed.set(
    watershed.root(document_a),
    "tempo",
    watershed.pact_map_handle_of(pact_a),
  )
  sluice_js.settle(sluice)

  let assert Ok(handle) = watershed.get(watershed.root(document_b), "tempo")
  let assert Ok(pact_b) = watershed.resolve_pact_map(document_b, handle)
  let assert Ok(pact_c) = watershed.resolve_pact_map(document_c, handle)

  // A proposes. Hold C so it cannot sign off, then drain everything else: the
  // pact must still be pending, because C is in the quorum and has not agreed.
  sluice_js.pause(sluice, document_c)
  watershed.pact_map_set(pact_a, "bpm", json.int(120))
  sluice_js.settle(sluice)

  watershed.pact_map_is_pending(pact_a, "bpm") |> expect.to_be_true()
  watershed.pact_map_is_pending(pact_b, "bpm") |> expect.to_be_true()
  watershed.pact_map_get(pact_a, "bpm") |> expect.to_equal(Error(Nil))

  // The signoff list is the *outstanding* one — A and B have already signed
  // off, so what remains names exactly the client being waited on: C. That is
  // the assertion a two-client test cannot make. It also pins the quorum's
  // membership precisely, where a length check would not: under the old
  // `[self, author]` quorum A signs off alone and nothing is ever pending here.
  let assert Ok(id_c) = sluice_js.client_id(sluice, document_c)
  let outstanding = [client_id.to_int(id_c)]
  watershed.pact_map_pending_signoffs(pact_a, "bpm")
  |> expect.to_equal(Ok(outstanding))
  watershed.pact_map_pending_signoffs(pact_b, "bpm")
  |> expect.to_equal(Ok(outstanding))
  // Nothing is accepted yet, so there are no accepted details to read.
  watershed.pact_map_get_with_details(pact_a, "bpm")
  |> expect.to_equal(Error(Nil))

  // Release C; its signoff drains the list and the value is accepted by all.
  sluice_js.resume(sluice, document_c)
  sluice_js.settle(sluice)

  watershed.pact_map_is_pending(pact_a, "bpm") |> expect.to_be_false()
  watershed.pact_map_is_pending(pact_b, "bpm") |> expect.to_be_false()
  watershed.pact_map_is_pending(pact_c, "bpm") |> expect.to_be_false()
  watershed.pact_map_get(pact_a, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("120"))
  watershed.pact_map_get(pact_c, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("120"))

  // Once accepted there is nothing left to sign off, and the accepted entry
  // carries the sequence number the pact settled at.
  watershed.pact_map_pending_signoffs(pact_a, "bpm")
  |> expect.to_equal(Error(Nil))
  let assert Ok(accepted) = watershed.pact_map_get_with_details(pact_a, "bpm")
  { accepted.sequence_number > 0 } |> expect.to_be_true()
}

@target(javascript)
/// `client_id` exists so a client can find *itself* in a list some kernel
/// reports about the room. That is the only claim worth testing, and it is a
/// claim about agreement between two independent derivations: the id the
/// facade hands out, and the integer a consensus kernel writes into a signoff
/// list. This asserts they name the same client.
///
/// The stale-cache failure is the reason it matters. An app that reads its id
/// once and keeps it will silently stop matching after a reconnect assigns a
/// new one, and the symptom — a pending list that never says "you" — looks
/// like a rendering bug rather than an identity one.
pub fn client_id_matches_the_id_kernels_report_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "client-id-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")

  // Before the handshake there is no server-assigned id to report, and the
  // honest answer is `None` rather than a placeholder that would quietly
  // match nothing.
  watershed.client_id(document_a) |> expect.to_equal(None)

  sluice_js.settle(sluice)
  let assert Some(id_a) = watershed.client_id(document_a)
  let assert Some(id_c) = watershed.client_id(document_c)
  { id_a != id_c } |> expect.to_be_true()
  // The facade agrees with the sluice about who this client is.
  sluice_js.client_id(sluice, document_a) |> expect.to_equal(Ok(id_a))

  let assert Ok(pact_a) = watershed.create_pact_map(document_a)
  watershed.set(
    watershed.root(document_a),
    "tempo",
    watershed.pact_map_handle_of(pact_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "tempo")
  let assert Ok(pact_c) = watershed.resolve_pact_map(document_c, handle)

  // Hold C, propose, and the outstanding signoff list names exactly C — which
  // C can now recognise as itself, going through the public derivation an app
  // would use.
  sluice_js.pause(sluice, document_c)
  watershed.pact_map_set(pact_a, "bpm", json.int(128))
  sluice_js.settle(sluice)

  watershed.pact_map_pending_signoffs(pact_a, "bpm")
  |> expect.to_equal(Ok([client_id.to_int(id_c)]))

  // And from C's own side: "is the room waiting on me?" is answerable.
  sluice_js.resume(sluice, document_c)
  sluice_js.settle(sluice)
  let assert Some(id_c_now) = watershed.client_id(document_c)
  let waiting_on_me = case watershed.pact_map_pending_signoffs(pact_c, "bpm") {
    Ok(ids) -> list.contains(ids, client_id.to_int(id_c_now))
    Error(Nil) -> False
  }
  waiting_on_me |> expect.to_be_false()
}

// ─────────────────────────────────────────────────────────────────────────────
// Subscriptions on the kinds that had none (FP3)
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
pub fn unsubscribe_stops_later_local_and_remote_events_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "unsubscribe-stops-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let map_a = watershed.root(document_a)
  let map_b = watershed.root(document_b)
  let seen = transport_js.new_cell([])
  let token =
    watershed.subscribe(map_a, fn(_event) {
      transport_js.set_cell(seen, ["event", ..transport_js.get_cell(seen)])
    })

  watershed.set(map_a, "local-1", json.int(1))
  watershed.unsubscribe(token)
  watershed.unsubscribe(token)
  watershed.set(map_a, "local-2", json.int(2))
  watershed.set(map_b, "remote", json.int(3))
  sluice_js.settle(sluice)

  transport_js.get_cell(seen) |> expect.to_equal(["event"])
  watershed.get(map_a, "remote") |> expect.to_equal(Ok(json.int(3)))
}

@target(javascript)
pub fn unsubscribe_self_cancellation_does_not_skip_unrelated_subscribers_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "unsubscribe-self-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let map = watershed.root(document)
  let self_calls = transport_js.new_cell([])
  let other_calls = transport_js.new_cell([])
  let self_token = transport_js.new_cell(None)

  let _other =
    watershed.subscribe(map, fn(_event) {
      transport_js.set_cell(other_calls, [
        "other",
        ..transport_js.get_cell(other_calls)
      ])
    })
  let token =
    watershed.subscribe(map, fn(_event) {
      let assert Some(token) = transport_js.get_cell(self_token)
      watershed.unsubscribe(token)
      transport_js.set_cell(self_calls, [
        "self",
        ..transport_js.get_cell(self_calls)
      ])
    })
  transport_js.set_cell(self_token, Some(token))

  watershed.set(map, "a", json.int(1))
  watershed.set(map, "b", json.int(2))

  transport_js.get_cell(self_calls) |> expect.to_equal(["self"])
  transport_js.get_cell(other_calls)
  |> expect.to_equal(["other", "other"])
}

@target(javascript)
pub fn unsubscribe_of_another_subscriber_keeps_the_current_snapshot_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "unsubscribe-snapshot-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let map = watershed.root(document)
  let victim_calls = transport_js.new_cell([])
  let remover_calls = transport_js.new_cell([])

  let victim =
    watershed.subscribe(map, fn(_event) {
      transport_js.set_cell(victim_calls, [
        "victim",
        ..transport_js.get_cell(victim_calls)
      ])
    })
  let _remover =
    watershed.subscribe(map, fn(_event) {
      watershed.unsubscribe(victim)
      transport_js.set_cell(remover_calls, [
        "remover",
        ..transport_js.get_cell(remover_calls)
      ])
    })

  watershed.set(map, "a", json.int(1))
  watershed.set(map, "b", json.int(2))

  transport_js.get_cell(victim_calls) |> expect.to_equal(["victim"])
  transport_js.get_cell(remover_calls)
  |> expect.to_equal(["remover", "remover"])
}

@target(javascript)
/// A PN-counter subscriber learns about a *peer's* update. Before this existed
/// the kind was write-and-poll: an app could increment and read but had no way
/// to hear that anyone else had.
pub fn subscribe_pn_counter_observes_a_peer_update_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "pn-subscribe-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(counter_a) = watershed.create_pn_counter(document_a)
  watershed.set(
    watershed.root(document_a),
    "votes",
    watershed.pn_counter_handle_of(counter_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "votes")
  let assert Ok(counter_b) = watershed.resolve_pn_counter(document_b, handle)

  // B watches; A moves the counter.
  let seen = transport_js.new_cell([])
  watershed.subscribe_pn_counter(counter_b, fn(event) {
    transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
  })
  watershed.pn_counter_update(counter_a, -3)
  sluice_js.settle(sluice)

  { !list.is_empty(transport_js.get_cell(seen)) } |> expect.to_be_true()
  watershed.pn_counter_value(counter_b) |> expect.to_equal(Ok(-3))
}

@target(javascript)
/// A PactMap subscriber sees both consensus transitions in order:
/// `WentPending` when the proposal is sequenced, `WentAccepted` once the
/// signoff list drains. Those two events *are* the protocol — without them the
/// one interesting thing about the kind is unobservable.
pub fn subscribe_pact_map_observes_both_transitions_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "pact-subscribe-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)

  let assert Ok(pact_a) = watershed.create_pact_map(document_a)
  watershed.set(
    watershed.root(document_a),
    "tempo",
    watershed.pact_map_handle_of(pact_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "tempo")
  let assert Ok(pact_b) = watershed.resolve_pact_map(document_b, handle)
  let assert Ok(_pact_c) = watershed.resolve_pact_map(document_c, handle)

  let seen = transport_js.new_cell([])
  watershed.subscribe_pact_map(pact_b, fn(event) {
    transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
  })

  // Hold C so the pending window is a state, not a race.
  sluice_js.pause(sluice, document_c)
  watershed.pact_map_set(pact_a, "bpm", json.int(120))
  sluice_js.settle(sluice)
  transport_js.get_cell(seen)
  |> expect.to_equal([pact_map_kernel.WentPending("bpm")])

  sluice_js.resume(sluice, document_c)
  sluice_js.settle(sluice)
  transport_js.get_cell(seen)
  |> expect.to_equal([
    pact_map_kernel.WentAccepted("bpm"),
    pact_map_kernel.WentPending("bpm"),
  ])
}

@target(javascript)
/// A FIFO work queue subscriber sees a peer's append land on the queue.
pub fn subscribe_fifo_work_queue_observes_a_peer_add_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "ordered-subscribe-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(queue_a) = watershed.create_fifo_work_queue(document_a)
  watershed.set(
    watershed.root(document_a),
    "jobs",
    watershed.fifo_work_queue_handle_of(queue_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "jobs")
  let assert Ok(queue_b) = watershed.resolve_fifo_work_queue(document_b, handle)

  let seen = transport_js.new_cell([])
  watershed.subscribe_fifo_work_queue(queue_b, fn(event) {
    transport_js.set_cell(seen, [event, ..transport_js.get_cell(seen)])
  })
  watershed.fifo_work_queue_add(queue_a, json.string("job1"))
  sluice_js.settle(sluice)

  { !list.is_empty(transport_js.get_cell(seen)) } |> expect.to_be_true()
  watershed.fifo_work_queue_size(queue_b) |> expect.to_equal(Ok(1))
}

@target(javascript)
/// The full job lifecycle — add, acquire, release, re-acquire, complete — is
/// observable end to end from both sides: the author's subscriber sees each
/// operation land on ack with `local: True`, a peer's with `local: False`, and
/// a release surfaces as `Added(newly_added: False)` rather than a distinct
/// event, which is the shape the work-queue demo renders "job returned to
/// queue" from.
pub fn subscribe_fifo_work_queue_observes_the_full_lifecycle_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "ordered-lifecycle-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let assert Ok(queue_a) = watershed.create_fifo_work_queue(document_a)
  watershed.set(
    watershed.root(document_a),
    "jobs",
    watershed.fifo_work_queue_handle_of(queue_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "jobs")
  let assert Ok(queue_b) = watershed.resolve_fifo_work_queue(document_b, handle)

  let seen_a = transport_js.new_cell([])
  watershed.subscribe_fifo_work_queue(queue_a, fn(event) {
    transport_js.set_cell(seen_a, [event, ..transport_js.get_cell(seen_a)])
  })
  let seen_b = transport_js.new_cell([])
  watershed.subscribe_fifo_work_queue(queue_b, fn(event) {
    transport_js.set_cell(seen_b, [event, ..transport_js.get_cell(seen_b)])
  })

  let job = json.string("job1")
  let assert Some(id_a) = watershed.client_id(document_a)
  let owner = Some(client_id.to_int(id_a))

  watershed.fifo_work_queue_add(queue_a, job)
  sluice_js.settle(sluice)
  watershed.fifo_work_queue_size(queue_b) |> expect.to_equal(Ok(1))
  watershed.fifo_work_queue_items(queue_b) |> expect.to_equal([job])
  watershed.fifo_work_queue_jobs(queue_b) |> expect.to_equal([])

  let outcomes = transport_js.new_cell([])
  let on_outcome = fn(outcome) {
    transport_js.set_cell(outcomes, [outcome, ..transport_js.get_cell(outcomes)])
  }

  let first_acquire =
    watershed.fifo_work_queue_acquire_with_outcome(queue_a, on_outcome)
  sluice_js.settle(sluice)
  watershed.fifo_work_queue_size(queue_b) |> expect.to_equal(Ok(0))
  watershed.fifo_work_queue_items(queue_b) |> expect.to_equal([])
  watershed.fifo_work_queue_jobs(queue_b)
  |> expect.to_equal([
    #(first_acquire, fifo_work_queue_kernel.JobEntry(job, owner)),
  ])
  transport_js.get_cell(outcomes)
  |> expect.to_equal([
    fifo_work_queue_kernel.AcquiredItem(first_acquire, job),
  ])

  watershed.fifo_work_queue_release(queue_a, first_acquire)
  sluice_js.settle(sluice)
  watershed.fifo_work_queue_size(queue_b) |> expect.to_equal(Ok(1))
  watershed.fifo_work_queue_jobs(queue_b) |> expect.to_equal([])

  let second_acquire = watershed.fifo_work_queue_acquire(queue_a)
  sluice_js.settle(sluice)
  watershed.fifo_work_queue_complete(queue_a, second_acquire)
  sluice_js.settle(sluice)
  watershed.fifo_work_queue_size(queue_b) |> expect.to_equal(Ok(0))
  watershed.fifo_work_queue_items(queue_b) |> expect.to_equal([])
  watershed.fifo_work_queue_jobs(queue_b) |> expect.to_equal([])

  // An acquire that sequences against a drained queue resolves `QueueEmpty` —
  // and emits no event, which is why the outcome channel exists at all.
  let _losing_acquire =
    watershed.fifo_work_queue_acquire_with_outcome(queue_a, on_outcome)
  sluice_js.settle(sluice)
  transport_js.get_cell(outcomes)
  |> expect.to_equal([
    fifo_work_queue_kernel.QueueEmpty,
    fifo_work_queue_kernel.AcquiredItem(first_acquire, job),
  ])

  let lifecycle = fn(local) {
    [
      fifo_work_queue_kernel.Added(job, True, local),
      fifo_work_queue_kernel.Acquired(job, owner, local),
      fifo_work_queue_kernel.Added(job, False, local),
      fifo_work_queue_kernel.Acquired(job, owner, local),
      fifo_work_queue_kernel.Completed(job, local),
    ]
  }
  transport_js.get_cell(seen_a)
  |> list.reverse
  |> expect.to_equal(lifecycle(True))
  transport_js.get_cell(seen_b)
  |> list.reverse
  |> expect.to_equal(lifecycle(False))
}

@target(javascript)
/// A late joiner must reconstruct the same lock queue everyone else holds —
/// including for a client that volunteered and has since disconnected.
///
/// This passes today, but not for a good reason, and that is why it is pinned
/// here. `task_manager_kernel.apply_volunteer_core` guards on
/// `list.contains(quorum, author)`, and `runtime_core.quorum_of` unions the
/// operation's author into the quorum unconditionally — so the guard has never
/// once been able to fail. It is dead code holding a live invariant.
///
/// Making the replay roster time-correct means that union can stop hiding the
/// guard, and this is the test that says whether activating it broke anything.
/// It should not: a client's `join` is always sequenced before any operation it
/// authors, so a correctly reconstructed roster contains the author at the
/// point their `Volunteer` is replayed.
pub fn task_manager_replays_the_same_queue_for_a_late_joiner_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "tm-replay-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)

  let assert Ok(tm_a) = watershed.create_task_manager(document_a)
  watershed.set(
    watershed.root(document_a),
    "roles",
    watershed.task_manager_handle_of(tm_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "roles")
  let assert Ok(tm_c) = watershed.resolve_task_manager(document_c, handle)

  // C takes the role, A queues behind it.
  watershed.volunteer_for_task(tm_c, "leader")
  sluice_js.settle(sluice)
  watershed.volunteer_for_task(tm_a, "leader")
  sluice_js.settle(sluice)
  let assert Some(id_c) = watershed.client_id(document_c)
  let assert Some(id_a) = watershed.client_id(document_a)
  watershed.task_queues(tm_a)
  |> expect.to_equal([
    #("leader", [client_id.to_int(id_c), client_id.to_int(id_a)]),
  ])

  // C vanishes; the role passes to A.
  sluice_js.disconnect(sluice, document_c)
  sluice_js.settle(sluice)
  watershed.task_assigned(tm_a, "leader") |> expect.to_be_true()

  // A client arriving now replays `volunteer(C)`, `volunteer(A)`, `leave(C)`
  // — a history in which the first volunteer comes from a client that is no
  // longer in the room — and must land on the same queue A holds.
  let document_d = sluice_js.connect(sluice, "user-late")
  sluice_js.settle(sluice)
  let assert Ok(handle_d) = watershed.get(watershed.root(document_d), "roles")
  let assert Ok(tm_d) = watershed.resolve_task_manager(document_d, handle_d)

  watershed.task_queues(tm_d)
  |> expect.to_equal([#("leader", [client_id.to_int(id_a)])])
  watershed.task_queues(tm_d)
  |> expect.to_equal(watershed.task_queues(tm_a))
}

@target(javascript)
/// Replaying a settled pact must reproduce its *outcome*, not re-run its
/// protocol against today's room.
///
/// The joiner was not in the room when the proposal was sequenced, so it is
/// not in that proposal's quorum, owes no `Accept`, and must simply observe
/// the value the room already agreed. Getting this wrong made a document with
/// an agreed `PactMap` key unjoinable: the joiner wrote itself into a quorum
/// it was never part of, reconstructed the settled pact as pending on itself,
/// and — against a real server — sent peers an `Accept` for a pact they had
/// long since settled, which they rejected as `UnexpectedAccept`.
///
/// The second half covers the case a roster-only fix would still break: one of
/// the clients that *did* sign off has since left, so the joiner replays an
/// `Accept` from a client that is not in the room now and never will be.
pub fn a_settled_pact_replays_intact_for_a_late_joiner_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "pact-replay-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)

  let assert Ok(pact_a) = watershed.create_pact_map(document_a)
  watershed.set(
    watershed.root(document_a),
    "tempo",
    watershed.pact_map_handle_of(pact_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "tempo")

  watershed.pact_map_set(pact_a, "bpm", json.int(128))
  sluice_js.settle(sluice)
  watershed.pact_map_is_pending(pact_a, "bpm") |> expect.to_be_false()

  // A fourth client joins and replays `Set` + three `Accept`s.
  let document_d = sluice_js.connect(sluice, "user-d")
  sluice_js.settle(sluice)
  let assert Ok(pact_d) = watershed.resolve_pact_map(document_d, handle)
  watershed.pact_map_get(pact_d, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("128"))
  watershed.pact_map_is_pending(pact_d, "bpm") |> expect.to_be_false()
  watershed.pact_map_pending_signoffs(pact_d, "bpm")
  |> expect.to_equal(Error(Nil))

  // C — one of the three that signed off — leaves. A fifth client then joins
  // and replays an `Accept` authored by a client no longer in the room.
  sluice_js.disconnect(sluice, document_c)
  sluice_js.settle(sluice)
  let document_e = sluice_js.connect(sluice, "user-e")
  sluice_js.settle(sluice)
  let assert Ok(pact_e) = watershed.resolve_pact_map(document_e, handle)
  watershed.pact_map_get(pact_e, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("128"))
  watershed.pact_map_is_pending(pact_e, "bpm") |> expect.to_be_false()

  // Both newcomers are full members now: a fresh proposal waits on them and
  // reaches them.
  watershed.pact_map_set(pact_d, "bpm", json.int(96))
  sluice_js.settle(sluice)
  watershed.pact_map_get(pact_e, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("96"))
  watershed.pact_map_get(pact_a, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("96"))
}

// ─────────────────────────────────────────────────────────────────────────────
// Reconnect
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// The primitive itself: the socket goes, the client comes back under a new
/// identity, and the document it was editing is still there.
pub fn reconnect_rejoins_under_a_fresh_client_id_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "reconnect-id-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  watershed.set(watershed.root(document_a), "before", json.int(1))
  sluice_js.settle(sluice)
  let assert Ok(was) = sluice_js.client_id(sluice, document_a)

  sluice_js.reconnect(sluice, document_a)
  sluice_js.settle(sluice)

  let assert Ok(now) = sluice_js.client_id(sluice, document_a)
  { now != was } |> expect.to_be_true()

  // The core survived the drop, and the link is live in both directions again.
  watershed.get(watershed.root(document_a), "before")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("1"))
  watershed.set(watershed.root(document_a), "after", json.int(2))
  sluice_js.settle(sluice)
  watershed.get(watershed.root(document_b), "after")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("2"))
}

@target(javascript)
/// A client that reconnects into a live proposal converges: it owes a signoff
/// under the identity it came back with, discovers that while still catching
/// up, and the room settles.
///
/// The companion in the erlang driver
/// (`a_released_accept_is_not_sent_twice_across_a_reconnect_test`) is the one
/// that *pins* the double-send this exercises the shape of — it fails with that
/// fix reverted, and this does not. The JS runtime carries the same defect and
/// the same fix, but reports core errors by failing the connection rather than
/// crashing, and no scripting of this window has yet made the duplicate
/// observable here. Treat the erlang test as the regression guard.
pub fn a_reconnect_with_a_live_proposal_converges_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "reconnect-accept-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)

  let assert Ok(pact_a) = watershed.create_pact_map(document_a)
  watershed.set(
    watershed.root(document_a),
    "settings",
    watershed.pact_map_handle_of(pact_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "settings")
  let assert Ok(pact_b) = watershed.resolve_pact_map(document_b, handle)
  let assert Ok(pact_c) = watershed.resolve_pact_map(document_c, handle)

  // Put C far enough behind that its catch-up comes back as one batch.
  sluice_js.pause(sluice, document_c)
  watershed.set(watershed.root(document_a), "filler", json.int(1))
  sluice_js.settle(sluice)

  // Rejoin C, then propose *before* delivering anything. The proposal is
  // sequenced after C's new join, so the signoff list names the identity C now
  // has and C genuinely owes an `Accept` — which it discovers while still
  // catching up, in the same batch that completes its reconnect.
  sluice_js.reconnect(sluice, document_c)
  watershed.pact_map_set(pact_a, "bpm", json.int(128))
  sluice_js.settle(sluice)

  watershed.get(watershed.root(document_c), "filler")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("1"))
  watershed.pact_map_get(pact_a, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("128"))
  watershed.pact_map_get(pact_c, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("128"))
  watershed.pact_map_is_pending(pact_b, "bpm") |> expect.to_be_false()

  // C is still a working client. This is the assertion that discriminates: the
  // JS runtime reports a core error by failing the connection rather than
  // crashing, so a duplicate ack leaves a quietly dead client whose state still
  // reads correctly. Only writing through it notices.
  watershed.set(watershed.root(document_c), "after", json.int(3))
  sluice_js.settle(sluice)
  watershed.get(watershed.root(document_a), "after")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("3"))
}

@target(javascript)
/// A proposal sequenced while a client is away must not gain a signoff from
/// the identity that client comes back under. The erlang driver's companion
/// carries the full explanation; this is the parity check, since the fix lives
/// in the shared `runtime_core`.
pub fn a_proposal_made_while_away_does_not_gain_the_returning_client_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "reconnect-window-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  let document_c = sluice_js.connect(sluice, "user-c")
  sluice_js.settle(sluice)

  let assert Ok(pact_a) = watershed.create_pact_map(document_a)
  watershed.set(
    watershed.root(document_a),
    "settings",
    watershed.pact_map_handle_of(pact_a),
  )
  sluice_js.settle(sluice)
  let assert Ok(handle) = watershed.get(watershed.root(document_b), "settings")
  let assert Ok(pact_b) = watershed.resolve_pact_map(document_b, handle)
  let assert Ok(_) = watershed.resolve_pact_map(document_c, handle)

  // Hold B so the proposal is still outstanding when C returns: a settled pact
  // ignores a stray `Accept`, a pending one rejects it.
  sluice_js.pause(sluice, document_b)
  sluice_js.drop(sluice, document_c)
  watershed.pact_map_set(pact_a, "bpm", json.int(128))
  sluice_js.settle(sluice)
  watershed.pact_map_is_pending(pact_a, "bpm") |> expect.to_be_true()

  sluice_js.rejoin(sluice, document_c)
  sluice_js.settle(sluice)
  sluice_js.resume(sluice, document_b)
  sluice_js.settle(sluice)

  let assert Ok(pact_c) = watershed.resolve_pact_map(document_c, handle)
  watershed.pact_map_get(pact_c, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("128"))
  watershed.pact_map_is_pending(pact_c, "bpm") |> expect.to_be_false()

  // The room is still usable afterwards — C's connection survived.
  watershed.pact_map_set(pact_b, "bpm", json.int(96))
  sluice_js.settle(sluice)
  watershed.pact_map_get(pact_c, "bpm")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("96"))
}

// ─────────────────────────────────────────────────────────────────────────────
// The offline toggle
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// A client goes offline, keeps editing, and its edits land when it returns.
///
/// Neither existing hook expresses this. `force_reconnect` reconnects on the
/// next statement, so there is no window to edit in; `close` parks the runtime
/// in `Failed` with no way out, so coming back means a fresh `connect` — a new
/// core, and the pending queue this asserts the survival of is gone with it.
pub fn go_offline_holds_edits_until_go_online_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "offline-toggle-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  watershed.go_offline(document_a)
  sluice_js.settle(sluice)
  watershed.diagnostics(document_a).phase |> expect.to_equal("reconnecting")

  // A keeps painting with the socket away: the edit is optimistically visible
  // to A and to nobody else.
  watershed.set(watershed.root(document_a), "offline", json.int(7))
  sluice_js.settle(sluice)
  watershed.get(watershed.root(document_a), "offline")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("7"))
  watershed.get(watershed.root(document_b), "offline")
  |> expect.to_equal(Error(Nil))

  watershed.go_online(document_a)
  sluice_js.settle(sluice)

  watershed.diagnostics(document_a).phase |> expect.to_equal("ready")
  watershed.get(watershed.root(document_b), "offline")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("7"))
}

@target(javascript)
/// Both halves of the room edit while one of them is away, and the reunion is
/// the union of the two. This is the claim the pixel canvas makes out loud.
pub fn edits_made_on_both_sides_of_an_offline_window_merge_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "offline-merge-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  watershed.go_offline(document_a)
  sluice_js.settle(sluice)

  // Disjoint regions, painted concurrently by a client that cannot hear and a
  // client that cannot be heard.
  watershed.set(watershed.root(document_a), "from-a", json.int(1))
  watershed.set(watershed.root(document_b), "from-b", json.int(2))
  sluice_js.settle(sluice)

  watershed.go_online(document_a)
  sluice_js.settle(sluice)

  list.each([document_a, document_b], fn(document) {
    let root = watershed.root(document)
    watershed.get(root, "from-a")
    |> result.map(json.to_string)
    |> expect.to_equal(Ok("1"))
    watershed.get(root, "from-b")
    |> result.map(json.to_string)
    |> expect.to_equal(Ok("2"))
  })
}

@target(javascript)
/// The same key written on both sides of the window settles the same way for
/// everyone. Which writer wins is the kernel's business and deliberately not
/// asserted — only that the room agrees on one answer.
pub fn a_key_contested_across_an_offline_window_converges_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "offline-contested-js")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  watershed.go_offline(document_a)
  sluice_js.settle(sluice)

  watershed.set(watershed.root(document_a), "cell", json.string("a"))
  watershed.set(watershed.root(document_b), "cell", json.string("b"))
  sluice_js.settle(sluice)

  watershed.go_online(document_a)
  sluice_js.settle(sluice)

  let seen_by_a = watershed.get(watershed.root(document_a), "cell")
  seen_by_a
  |> expect.to_equal(watershed.get(watershed.root(document_b), "cell"))
  seen_by_a |> result.is_ok |> expect.to_be_true()
}

@target(javascript)
/// `go_offline` is only meaningful from a live connection, and `go_online` only
/// from a held one. Both are no-operations otherwise rather than errors, so a
/// UI can bind them to a toggle without tracking the phase itself.
pub fn the_offline_toggle_is_inert_outside_its_phase_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "offline-inert-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  // Already online.
  watershed.go_online(document)
  watershed.diagnostics(document).phase |> expect.to_equal("ready")

  // Already offline.
  watershed.go_offline(document)
  watershed.go_offline(document)
  sluice_js.settle(sluice)
  watershed.diagnostics(document).phase |> expect.to_equal("reconnecting")

  watershed.go_online(document)
  sluice_js.settle(sluice)
  watershed.diagnostics(document).phase |> expect.to_equal("ready")
}

@target(javascript)
pub fn operations_since_summary_counts_the_unsummarized_log_test() -> Nil {
  // Nothing has summarized this document, so every sequenced message is drift
  // a joining client would have to replay. That number is what the automatic
  // policy thresholds on, and diagnostics carries it for a debug UI.
  let sluice = sluice_js.start(tenant: "default", document: "summary-drift-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let before = watershed.operations_since_summary(document)
  { before > 0 } |> expect.to_be_true()

  watershed.set(watershed.root(document), "a", json.int(1))
  watershed.set(watershed.root(document), "b", json.int(2))
  sluice_js.settle(sluice)

  watershed.operations_since_summary(document) |> expect.to_equal(before + 2)
  watershed.diagnostics(document).operations_since_summary
  |> expect.to_equal(before + 2)
}

@target(javascript)
pub fn automatic_summaries_are_enabled_by_default_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "summary-default-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  let remaining = 499 - watershed.operations_since_summary(document)
  list.repeat(Nil, remaining)
  |> list.each(fn(_) {
    watershed.set(watershed.root(document), "tick", json.int(1))
    sluice_js.settle(sluice)
  })
  watershed.operations_since_summary(document) |> expect.to_equal(499)
  watershed.diagnostics(document).summary_pending |> expect.to_be_false()

  watershed.set(watershed.root(document), "tick", json.int(2))
  sluice_js.settle(sluice)
  watershed.operations_since_summary(document) |> expect.to_equal(500)
  watershed.diagnostics(document).summary_pending |> expect.to_be_true()

  watershed.stop_auto_summarize(document)
  sluice_js.advance(sluice, 3000)
  watershed.diagnostics(document).summary_pending |> expect.to_be_false()
  watershed.set(watershed.root(document), "tick", json.int(3))
  sluice_js.settle(sluice)
  watershed.diagnostics(document).summary_pending |> expect.to_be_false()

  watershed.auto_summarize(
    document,
    summary_policy.policy()
      |> summary_policy.with_threshold(1)
      |> summary_policy.with_jitter_milliseconds(0),
  )
  watershed.set(watershed.root(document), "tick", json.int(4))
  sluice_js.settle(sluice)
  watershed.diagnostics(document).summary_pending |> expect.to_be_true()
  watershed.close(document)
}

@target(javascript)
pub fn an_armed_summary_waits_out_its_jitter_window_test() -> Nil {
  // The wake-up is scheduled, not immediate: on the sluice's logical clock
  // nothing happens until `advance` reaches the delay. This is the only place
  // the JS timer path runs deterministically — a live attempt needs storage.
  let sluice = sluice_js.start(tenant: "default", document: "summary-timer-js")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)

  // No jitter, so the wake-up is due immediately — but "due" is on the
  // sluice's clock, and only `advance` fires it.
  let policy =
    summary_policy.policy()
    |> summary_policy.with_threshold(1)
    |> summary_policy.with_jitter_milliseconds(0)
  watershed.auto_summarize(document, policy)

  watershed.set(watershed.root(document), "a", json.int(1))
  sluice_js.settle(sluice)
  // Armed by the sequenced operation, and still waiting: delivering frames does
  // not move the clock.
  watershed.diagnostics(document).summary_pending |> expect.to_be_true()

  // The wake-up runs, and the attempt fails at the token gate — the sluice has
  // no storage and its documents carry no token. What matters is that the
  // document keeps working either way.
  sluice_js.advance(sluice, 0)
  watershed.diagnostics(document).summary_pending |> expect.to_be_false()
  sluice_js.settle(sluice)

  watershed.set(watershed.root(document), "b", json.int(2))
  sluice_js.settle(sluice)
  watershed.get(watershed.root(document), "b")
  |> expect.to_equal(Ok(json.int(2)))
  // The attempt failed, so nothing moved the checkpoint.
  { watershed.operations_since_summary(document) > 0 } |> expect.to_be_true()
}
