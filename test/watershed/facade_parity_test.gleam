//// Mechanical parity check across the three public facades.
////
//// The failure this exists to prevent is specific and has already happened
//// once: a sweep covered *one* axis of a kind, and got recorded as covering
//// all of them. "All 14 kinds have full typed-layer parity" was true for
//// channel lifecycle and false for operations, subscriptions, and runtime
//// semantics — and nothing mechanical could tell the difference, because
//// parity lived entirely in prose.
////
//// A kind is usable only when four axes hold:
////
////   1. lifecycle — create / ensure / resolve / handle / typed field pair
////   2. operations — the verbs that mutate and read it
////   3. subscription — how an app learns a peer changed something
////   4. runtime semantics — the wiring that implements the kernel's contract
////
//// Axes 1–3 are names, so this test checks them by name. Axis 4 is behaviour
//// and cannot be checked here — it is what the per-kind convergence and
//// integration tests are for. A kind can pass every assertion in this file and
//// still not do what its kernel promises; `PactMap` was exactly that case, with
//// a complete, well-named, fully-typed facade over a fabricated quorum.
////
//// This reads the facade sources as text rather than reflecting over exports,
//// because reflection is not available on both targets. Audit by full
//// inventory diff, never by prefix guess — a prefix grep is what once produced
//// a false "`ordered_*` is missing" report against a facade that had it.

import gleam/list
import gleam/set.{type Set}
import gleam/string
import simplifile
import test_support/expect

/// One channel kind and the names each facade must expose for it.
type Kind {
  Kind(
    name: String,
    /// create / ensure / resolve / handle / typed field pair.
    lifecycle: List(String),
    /// The verbs that mutate or read the kind.
    operations: List(String),
    /// Change notification.
    subscribes: List(String),
  )
}

fn kinds() -> List(Kind) {
  [
    Kind(
      "tree",
      [
        "create_tree",
        "create_tree_in",
        "open_tree",
        "resolve_tree",
        "inspect_tree",
        "set_tree_field",
        "resolve_tree_field",
      ],
      [],
      [],
    ),
    Kind(
      "data_store",
      ["create_data_store", "data_store_root", "create_map_in"],
      ["try_set_alias"],
      [],
    ),
    Kind(
      "map",
      [
        "create_map",
        "ensure_map",
        "resolve_map_field",
        "set_map_field",
        "handle_of",
        "resolve",
      ],
      ["set", "get", "delete", "has", "keys", "entries", "size", "clear"],
      ["subscribe"],
    ),
    Kind(
      "counter",
      [
        "create_counter",
        "ensure_counter",
        "resolve_counter",
        "resolve_counter_field",
        "set_counter_field",
        "counter_handle_of",
      ],
      ["increment", "counter_value"],
      ["subscribe_counter"],
    ),
    Kind(
      "pn_counter",
      [
        "create_pn_counter",
        "ensure_pn_counter",
        "resolve_pn_counter",
        "resolve_pn_counter_field",
        "set_pn_counter_field",
        "pn_counter_handle_of",
      ],
      ["pn_counter_update", "pn_counter_value"],
      ["subscribe_pn_counter"],
    ),
    Kind(
      "mv_register",
      [
        "create_mv_register",
        "ensure_mv_register",
        "resolve_mv_register",
        "resolve_mv_register_field",
        "set_mv_register_field",
        "mv_register_handle_of",
      ],
      ["mv_register_set", "mv_register_values"],
      ["subscribe_mv_register"],
    ),
    Kind(
      "or_map",
      [
        "create_or_map",
        "ensure_or_map",
        "resolve_or_map",
        "resolve_or_map_field",
        "set_or_map_field",
        "or_map_handle_of",
      ],
      [
        "or_map_set",
        "or_map_set_json",
        "or_map_remove",
        "or_map_value",
        "or_map_keys",
        "or_map_entries",
        "or_map_increment",
      ],
      ["subscribe_or_map"],
    ),
    Kind(
      "or_set",
      [
        "create_or_set",
        "ensure_or_set",
        "resolve_or_set",
        "resolve_or_set_field",
        "set_or_set_field",
        "or_set_handle_of",
      ],
      ["or_set_add", "or_set_remove", "or_set_contains", "or_set_values"],
      ["subscribe_or_set"],
    ),
    Kind(
      "g_set",
      [
        "create_g_set",
        "ensure_g_set",
        "resolve_g_set",
        "resolve_g_set_field",
        "set_g_set_field",
        "g_set_handle_of",
      ],
      ["g_set_add", "g_set_contains", "g_set_values"],
      ["subscribe_g_set"],
    ),
    Kind(
      "two_p_set",
      [
        "create_two_p_set",
        "ensure_two_p_set",
        "resolve_two_p_set",
        "resolve_two_p_set_field",
        "set_two_p_set_field",
        "two_p_set_handle_of",
      ],
      [
        "two_p_set_add",
        "two_p_set_remove",
        "two_p_set_contains",
        "two_p_set_values",
      ],
      ["subscribe_two_p_set"],
    ),
    Kind(
      "register_map",
      [
        "create_register_map",
        "ensure_register_map",
        "resolve_register_map",
        "resolve_register_map_field",
        "set_register_map_field",
        "register_map_handle_of",
      ],
      [
        "register_map_write",
        "register_map_read",
        "register_map_get",
        "register_map_keys",
        "register_map_versions",
      ],
      ["subscribe_register_map"],
    ),
    Kind(
      "sequence",
      [
        "create_sequence_crdt",
        "ensure_sequence_crdt",
        "resolve_sequence_crdt",
        "resolve_sequence_crdt_field",
        "set_sequence_crdt_field",
        "sequence_crdt_handle_of",
      ],
      [
        "sequence_crdt_insert",
        "sequence_crdt_delete",
        "sequence_crdt_replace",
        "sequence_crdt_move",
        "sequence_crdt_values",
        "sequence_crdt_length",
      ],
      ["subscribe_sequence_crdt"],
    ),
    Kind(
      "text",
      [
        "create_text_crdt",
        "ensure_text_crdt",
        "resolve_text_crdt",
        "resolve_text_crdt_field",
        "set_text_crdt_field",
        "text_crdt_handle_of",
      ],
      [
        "text_crdt_insert",
        "text_crdt_append",
        "text_crdt_delete_range",
        "text_crdt_replace_range",
        "text_crdt_value",
        "text_crdt_length",
        "text_crdt_snapshot",
        "text_crdt_substring",
        "text_crdt_anchor_at",
        "text_crdt_resolve_anchor",
      ],
      ["subscribe_text_crdt"],
    ),
    Kind(
      "rich_text_ot",
      [
        "create_rich_text_ot",
        "ensure_rich_text_ot",
        "resolve_rich_text_ot",
        "resolve_rich_text_ot_field",
        "set_rich_text_ot_field",
        "rich_text_ot_handle_of",
      ],
      ["submit_rich_text_ot", "rich_text_ot_view"],
      ["subscribe_rich_text_ot"],
    ),
    Kind(
      "json_ot",
      [
        "create_json_ot",
        "ensure_json_ot",
        "resolve_json_ot",
        "resolve_json_ot_field",
        "set_json_ot_field",
        "json_ot_handle_of",
      ],
      ["submit_json_ot", "json_ot_view"],
      ["subscribe_json_ot"],
    ),
    Kind(
      "directory",
      [
        "create_directory",
        "ensure_directory",
        "resolve_directory",
        "resolve_directory_field",
        "set_directory_field",
        "directory_handle_of",
      ],
      [
        "directory_set",
        "directory_get",
        "directory_delete",
        "directory_entries",
        "directory_clear",
        "directory_subdirectories",
        "directory_create_subdirectory",
        "directory_delete_subdirectory",
        "directory_has_subdirectory",
      ],
      ["subscribe_directory"],
    ),
    Kind(
      "pact_map",
      [
        "create_pact_map",
        "ensure_pact_map",
        "resolve_pact_map",
        "resolve_pact_map_field",
        "set_pact_map_field",
        "pact_map_handle_of",
      ],
      [
        "pact_map_set",
        "pact_map_delete",
        "pact_map_get",
        "pact_map_keys",
        "pact_map_is_pending",
        "pact_map_pending",
        "pact_map_pending_signoffs",
        "pact_map_get_with_details",
      ],
      ["subscribe_pact_map"],
    ),
    Kind(
      "fifo_work_queue",
      [
        "create_fifo_work_queue",
        "ensure_fifo_work_queue",
        "resolve_fifo_work_queue",
        "resolve_fifo_work_queue_field",
        "set_fifo_work_queue_field",
        "fifo_work_queue_handle_of",
      ],
      [
        "fifo_work_queue_add",
        "fifo_work_queue_acquire",
        "fifo_work_queue_acquire_with_outcome",
        "fifo_work_queue_complete",
        "fifo_work_queue_release",
        "fifo_work_queue_size",
        "fifo_work_queue_items",
        "fifo_work_queue_jobs",
      ],
      ["subscribe_fifo_work_queue"],
    ),
    Kind(
      "task_manager",
      [
        "create_task_manager",
        "ensure_task_manager",
        "resolve_task_manager",
        "resolve_task_manager_field",
        "set_task_manager_field",
        "task_manager_handle_of",
      ],
      [
        "volunteer_for_task",
        "abandon_task",
        "complete_task",
        "task_assigned",
        "task_queued",
        "task_queues",
      ],
      ["subscribe_task_manager"],
    ),
    Kind(
      "claims",
      [
        "create_claims",
        "ensure_claims",
        "resolve_claims",
        "resolve_claims_field",
        "set_claims_field",
        "claims_handle_of",
      ],
      ["claim_once", "get_claim", "has_claim", "compare_and_set_claim"],
      ["subscribe_claims"],
    ),
  ]
}

/// Names that legitimately exist on one facade only. Each is an escape hatch
/// into a target's own runtime representation, not a channel kind — so there is
/// nothing for the other facade to mirror.
const beam_only = [
  "runtime_subject",
  // BEAM keeps its Subject-returning APIs. These additive counterparts return
  // a Subject and token; JS subscriptions already return a token.
  "subscribe_cancellable",
  "subscribe_typed_cancellable",
  "subscribe_field_cancellable",
  "subscribe_counter_cancellable",
  "subscribe_pn_counter_cancellable",
  "subscribe_g_counter_cancellable",
  "subscribe_mv_register_cancellable",
  "subscribe_lww_register_cancellable",
  "subscribe_lww_map_cancellable",
  "subscribe_or_map_cancellable",
  "subscribe_or_set_cancellable",
  "subscribe_g_set_cancellable",
  "subscribe_two_p_set_cancellable",
  "subscribe_register_map_cancellable",
  "subscribe_claims_cancellable",
  "subscribe_task_manager_cancellable",
  "subscribe_pact_map_cancellable",
  "subscribe_json_ot_cancellable",
  "subscribe_directory_cancellable",
  "subscribe_fifo_work_queue_cancellable",
  "subscribe_sequence_crdt_cancellable",
  "subscribe_rich_text_ot_cancellable",
  "subscribe_text_crdt_cancellable",
]

/// `go_offline`/`go_online` are here for a reason that is about the transport,
/// not about taste. Holding a connection down needs a transport that can tell
/// "close" from "drop"; the BEAM's aquamarine channel cannot — `close` and
/// `drop` are the same teardown, and the receiver rejoins on `ChannelClosed`
/// by itself. Mirroring the pair there means suppressing that automatic rejoin,
/// which is a change to reconnect scheduling rather than a binding. Worth doing
/// if a BEAM client ever wants an offline mode; not worth doing speculatively.
const js_only = [
  "runtime_of", "diagnostics", "go_offline", "go_online", "unsubscribe",
  // Lustre uses this internal entry point after declaration and token checks.
  "create_tree_container_from_compiled",
]

/// `watershed_lustre` wraps the callback-shaped surface (`ensure_*`,
/// `subscribe_*`) and nothing else; edits and reads stay on `watershed`.
/// Kinds it has not been given bindings for go here.
///
/// Empty is the invariant, and the test below is two-sided about it: a new kind
/// that reaches the facades without Lustre bindings fails, and so does closing a
/// gap without deleting its entry. Neither direction can rot into prose.
const lustre_gaps: List(String) = []

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

/// Every kind exposes every lifecycle, operation, and subscription name on the
/// BEAM facade.
pub fn beam_facade_covers_every_axis_test() -> Nil {
  let exports = exports_of("src/watershed_beam.gleam")
  missing_names(exports, kinds()) |> expect.to_equal([])
}

/// ...and the same on the JS facade. Kept as a separate test so a failure names
/// which target regressed.
pub fn js_facade_covers_every_axis_test() -> Nil {
  let exports = exports_of("src/watershed.gleam")
  missing_names(exports, kinds()) |> expect.to_equal([])
}

/// The two facades expose the same surface, modulo the documented per-target
/// escape hatches. This is the check that would have caught `RichTextOt`
/// being absent from the JS facade for as long as it was.
pub fn facades_agree_with_each_other_test() -> Nil {
  let beam = exports_of("src/watershed_beam.gleam")
  let js = exports_of("src/watershed.gleam")

  set.difference(beam, js)
  |> set.difference(set.from_list(beam_only))
  |> sorted
  |> expect.to_equal([])

  set.difference(js, beam)
  |> set.difference(set.from_list(js_only))
  |> sorted
  |> expect.to_equal([])
}

/// `watershed_lustre` has an `ensure_*` and a `subscribe_*` for every kind
/// except the documented gaps — and the gap list names exactly those, so
/// closing one without updating the list fails here.
pub fn lustre_gaps_are_exactly_as_documented_test() -> Nil {
  let exports = exports_of("watershed_lustre/src/watershed_lustre.gleam")
  let expected =
    kinds()
    |> list.flat_map(fn(kind) {
      list.append(lustre_ensure_names(kind), kind.subscribes)
    })

  expected
  |> list.filter(fn(name) { !set.contains(exports, name) })
  |> list.unique
  |> list.sort(string.compare)
  |> expect.to_equal(list.sort(lustre_gaps, string.compare))
}

/// A guard on this file itself: if the source were unreadable or the extraction
/// broke, every assertion above would pass vacuously against an empty set.
pub fn extraction_actually_finds_exports_test() -> Nil {
  { set.size(exports_of("src/watershed_beam.gleam")) > 100 }
  |> expect.to_be_true()
  { set.size(exports_of("src/watershed.gleam")) > 100 }
  |> expect.to_be_true()
  { set.size(exports_of("watershed_lustre/src/watershed_lustre.gleam")) > 20 }
  |> expect.to_be_true()
}

pub fn tree_creation_has_public_facade_parity_test() -> Nil {
  let beam = exports_of("src/watershed_beam.gleam")
  let js = exports_of("src/watershed.gleam")
  { set.contains(beam, "create_tree") && set.contains(js, "create_tree") }
  |> expect.to_be_true()
  { !set.contains(beam, "ensure_tree") && !set.contains(js, "ensure_tree") }
  |> expect.to_be_true()
}

pub fn tree_container_creation_has_native_facade_parity_test() -> Nil {
  list.each(["src/watershed.gleam", "src/watershed_beam.gleam"], fn(path) {
    let exports = exports_of(path)
    list.each(
      [
        "create_tree_container",
        "create_tree_container_with_layout",
        "with_initial_tree",
      ],
      fn(name) { set.contains(exports, name) |> expect.to_be_true() },
    )
  })
}

pub fn tree_operations_have_one_target_independent_application_module_test() -> Nil {
  let exports = exports_of("src/watershed/tree.gleam")
  list.each(
    [
      "read_root", "required_root", "optional_root", "replace_root",
      "replace_root_new", "read", "get", "set", "set_new", "child",
      "optional_child", "narrow", "status", "array_get", "array_node",
      "array_insert", "array_insert_new", "array_remove", "array_move",
      "array_remove_node", "array_move_before", "map_get", "map_node", "map_set",
      "map_set_new", "map_delete", "transaction", "node_in_document", "fork",
      "merge", "rebase_onto", "branch_status", "compatibility", "upgrade_schema",
      "handle_of", "observe", "observe_node", "subscribe_changes",
      "subscribe_commits", "unsubscribe", "dispose", "revert",
      "revertible_status", "revertible_revision", "dispose_revertible",
    ],
    fn(name) { set.contains(exports, name) |> expect.to_be_true() },
  )
  list.each(["src/watershed.gleam", "src/watershed_beam.gleam"], fn(path) {
    exports_of(path)
    |> set.to_list
    |> list.filter(fn(name) {
      string.starts_with(name, "tree_")
      || string.starts_with(name, "subscribe_tree")
    })
    |> expect.to_equal([])
  })
  let effects = exports_of("watershed_lustre/src/watershed_lustre/tree.gleam")
  list.each(
    [
      "open", "create", "create_dev", "read_root", "observe",
      "subscribe_changes", "subscribe_commits", "transaction", "perform",
      "revert", "dispose_revertible", "unsubscribe", "dispose",
    ],
    fn(name) { set.contains(effects, name) |> expect.to_be_true() },
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

fn missing_names(exports: Set(String), kinds: List(Kind)) -> List(String) {
  kinds
  |> list.flat_map(fn(kind) {
    [kind.lifecycle, kind.operations, kind.subscribes]
    |> list.flatten
    |> list.filter(fn(name) { !set.contains(exports, name) })
    |> list.map(fn(name) { kind.name <> "." <> name })
  })
  |> list.sort(string.compare)
}

/// The `ensure_*` a Lustre binding would carry for this kind, derived from the
/// kind's own lifecycle list rather than re-spelled, so a renamed `ensure_*`
/// cannot drift out of sync with this table.
fn lustre_ensure_names(kind: Kind) -> List(String) {
  list.filter(kind.lifecycle, string.starts_with(_, "ensure_"))
}

/// Every `pub fn` name in a module, read from source. Reflection over exports
/// is not available on both targets, so this parses the declarations.
fn exports_of(path: String) -> Set(String) {
  let assert Ok(source) = simplifile.read(path)
  source
  |> string.split("\n")
  |> list.filter_map(fn(line) {
    case string.starts_with(line, "pub fn ") {
      False -> Error(Nil)
      True ->
        line
        |> string.drop_start(string.length("pub fn "))
        |> string.split("(")
        |> list.first
    }
  })
  |> list.map(string.trim)
  |> list.filter(fn(name) { name != "" })
  |> set.from_list
}

fn sorted(names: Set(String)) -> List(String) {
  names |> set.to_list |> list.sort(string.compare)
}
