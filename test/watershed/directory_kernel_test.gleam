import gleam/json
import gleam/list
import gleam/option.{None, Some}
import test_support/expect
import watershed/directory_kernel.{
  type DirectoryEvent, type DirectoryOperation, type DirectoryState,
  type SequencedMeta, Cleared, CreateSubDirectory, Delete, DeleteSubDirectory,
  Disposed, SequencedMeta, Set, SubDirectoryCreated, SubDirectoryDeleted,
  Undisposed, ValueChanged,
}

// ─── helpers ─────────────────────────────────────────────────────────────────

// Helpers report the expected kernel outcome when an operation fails.

fn local(
  r: Result(
    #(DirectoryState, List(DirectoryEvent), DirectoryOperation, Int),
    directory_kernel.KernelError,
  ),
) -> #(DirectoryState, List(DirectoryEvent), Int) {
  case r {
    Ok(#(state, events, _operation, id)) -> #(state, events, id)
    Error(_) -> panic as "expected local op to succeed"
  }
}

fn local_sub(
  r: Result(
    #(
      DirectoryState,
      List(DirectoryEvent),
      option.Option(DirectoryOperation),
      Int,
    ),
    directory_kernel.KernelError,
  ),
) -> #(
  DirectoryState,
  List(DirectoryEvent),
  option.Option(DirectoryOperation),
  Int,
) {
  case r {
    Ok(tuple) -> tuple
    Error(_) -> panic as "expected subdir op to succeed"
  }
}

fn ack(
  state: DirectoryState,
  operation: DirectoryOperation,
  meta: SequencedMeta,
) -> DirectoryState {
  case directory_kernel.ack_local(state, operation, meta) {
    Ok(s) -> s
    Error(_) -> panic as "expected ack to succeed"
  }
}

/// `apply_remote` as received by the tests' local client (id 0, matching the
/// `create_sub`/`ack` helpers), which is the `self` the dispose lifecycle
/// records on retained instances.
fn remote(
  state: DirectoryState,
  operation: DirectoryOperation,
  m: SequencedMeta,
) -> #(DirectoryState, List(DirectoryEvent)) {
  directory_kernel.apply_remote(state, operation, m, 0)
}

fn meta(
  author: Int,
  sequence_number: Int,
  reference_sequence_number: Int,
  client_sequence_number: Int,
) -> SequencedMeta {
  SequencedMeta(
    author: author,
    sequence_number: sequence_number,
    reference_sequence_number: reference_sequence_number,
    client_sequence_number: client_sequence_number,
  )
}

fn set(
  state: DirectoryState,
  path: String,
  key: String,
  value: Int,
) -> #(DirectoryState, List(DirectoryEvent), Int) {
  local(directory_kernel.set(state, path, key, json.int(value)))
}

fn create_sub(
  state: DirectoryState,
  path: String,
  name: String,
) -> #(
  DirectoryState,
  List(DirectoryEvent),
  option.Option(DirectoryOperation),
  Int,
) {
  local_sub(directory_kernel.create_subdirectory(state, path, name, 0))
}

// ─── basic storage ───────────────────────────────────────────────────────────

pub fn new_directory_is_empty_test() -> Nil {
  let state = directory_kernel.new()
  directory_kernel.entries(state, "/") |> expect.to_equal([])
  directory_kernel.get(state, "/", "k") |> expect.to_equal(Error(Nil))
  directory_kernel.subdirectories(state, "/") |> expect.to_equal([])
}

pub fn root_set_is_optimistically_visible_test() -> Nil {
  let #(state, events, _) = set(directory_kernel.new(), "/", "k", 1)
  directory_kernel.get(state, "/", "k") |> expect.to_equal(Ok(json.int(1)))
  events |> expect.to_equal([ValueChanged("/", "k", None, True)])
}

pub fn set_carries_previous_optimistic_value_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "k", 1)
  let #(_, events, _) = set(state, "/", "k", 2)
  events |> expect.to_equal([ValueChanged("/", "k", Some(json.int(1)), True)])
}

pub fn delete_hides_key_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "k", 1)
  let #(state, events, _) = local(directory_kernel.delete(state, "/", "k"))
  directory_kernel.get(state, "/", "k") |> expect.to_equal(Error(Nil))
  events |> expect.to_equal([ValueChanged("/", "k", Some(json.int(1)), True)])
}

pub fn clear_removes_all_and_emits_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "a", 1)
  let #(state, _, _) = set(state, "/", "b", 2)
  let #(state, events, _) = local(directory_kernel.clear(state, "/"))
  directory_kernel.entries(state, "/") |> expect.to_equal([])
  events
  |> expect.to_equal([
    Cleared("/", True),
    ValueChanged("/", "a", Some(json.int(1)), True),
    ValueChanged("/", "b", Some(json.int(2)), True),
  ])
}

pub fn set_to_missing_path_errors_test() -> Nil {
  case directory_kernel.set(directory_kernel.new(), "/nope", "k", json.int(1)) {
    Error(directory_kernel.PathNotFound("/nope")) -> Nil
    Error(directory_kernel.PathNotFound(_))
    | Error(directory_kernel.UnexpectedAck(..))
    | Error(directory_kernel.UnexpectedRollback(..))
    | Error(directory_kernel.InvalidName(_))
    | Error(directory_kernel.InvariantViolation(_))
    | Ok(_) -> panic as "expected PathNotFound"
  }
}

// ─── ack transparency ────────────────────────────────────────────────────────

pub fn ack_local_set_preserves_view_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "k", 1)
  let before = directory_kernel.entries(state, "/")
  let state = ack(state, Set("/", "k", json.int(1)), meta(0, 1, 0, 0))
  directory_kernel.entries(state, "/") |> expect.to_equal(before)
  // After ack the value is sequenced.
  directory_kernel.summary_tree(state).storage
  |> expect.to_equal([#("k", json.int(1))])
}

pub fn ack_out_of_order_errors_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "k", 1)
  case directory_kernel.ack_local(state, Delete("/", "k"), meta(0, 1, 0, 0)) {
    Error(directory_kernel.UnexpectedAck(_, _)) -> Nil
    Error(directory_kernel.UnexpectedRollback(..))
    | Error(directory_kernel.PathNotFound(_))
    | Error(directory_kernel.InvalidName(_))
    | Error(directory_kernel.InvariantViolation(_))
    | Ok(_) -> panic as "expected UnexpectedAck"
  }
}

// ─── remote suppression ──────────────────────────────────────────────────────

pub fn remote_set_emits_when_no_pending_test() -> Nil {
  let #(state, events) =
    remote(directory_kernel.new(), Set("/", "k", json.int(9)), meta(1, 1, 0, 0))
  events |> expect.to_equal([ValueChanged("/", "k", None, False)])
  directory_kernel.get(state, "/", "k") |> expect.to_equal(Ok(json.int(9)))
}

pub fn remote_set_suppressed_when_pending_masks_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "k", 1)
  let #(_, events) = remote(state, Set("/", "k", json.int(9)), meta(1, 1, 0, 0))
  events |> expect.to_equal([])
}

// ─── subdirectory lifecycle ──────────────────────────────────────────────────

pub fn create_subdirectory_visible_immediately_test() -> Nil {
  let #(state, events, operation, _) =
    create_sub(directory_kernel.new(), "/", "a")
  operation |> expect.to_equal(Some(CreateSubDirectory("/", "a")))
  events |> expect.to_equal([SubDirectoryCreated("/a", True)])
  directory_kernel.subdirectories(state, "/") |> expect.to_equal(["a"])
  directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_true()
}

pub fn nested_storage_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  let #(state, _, _) = set(state, "/a", "k", 7)
  directory_kernel.get(state, "/a", "k") |> expect.to_equal(Ok(json.int(7)))
  // Root storage is unaffected.
  directory_kernel.get(state, "/", "k") |> expect.to_equal(Error(Nil))
}

pub fn duplicate_create_does_not_duplicate_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  let #(state, events, operation, _) = create_sub(state, "/", "a")
  operation |> expect.to_equal(None)
  events |> expect.to_equal([])
  directory_kernel.subdirectories(state, "/") |> expect.to_equal(["a"])
}

pub fn invalid_subdirectory_name_errors_test() -> Nil {
  case
    directory_kernel.create_subdirectory(directory_kernel.new(), "/", "a/b", 0)
  {
    Error(directory_kernel.InvalidName("a/b")) -> Nil
    Error(directory_kernel.InvalidName(_))
    | Error(directory_kernel.UnexpectedAck(..))
    | Error(directory_kernel.UnexpectedRollback(..))
    | Error(directory_kernel.PathNotFound(_))
    | Error(directory_kernel.InvariantViolation(_))
    | Ok(_) -> panic as "expected InvalidName"
  }
}

pub fn local_delete_subdirectory_hides_and_disposes_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  // ack the create so it is sequenced
  let state = ack(state, CreateSubDirectory("/", "a"), meta(0, 1, 0, 0))
  let #(state, events, operation, _) =
    local_sub(directory_kernel.delete_subdirectory(state, "/", "a"))
  operation |> expect.to_equal(Some(DeleteSubDirectory("/", "a")))
  expect.to_be_true(list.contains(events, SubDirectoryDeleted("/a", True)))
  expect.to_be_true(list.contains(events, Disposed("/a")))
  directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_false()
}

pub fn remote_create_subdirectory_test() -> Nil {
  let #(state, events) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "b"),
      meta(1, 1, 0, 0),
    )
  events |> expect.to_equal([SubDirectoryCreated("/b", False)])
  directory_kernel.subdirectories(state, "/") |> expect.to_equal(["b"])
}

pub fn remote_delete_disposes_and_clears_test() -> Nil {
  let #(state, _) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "b"),
      meta(1, 1, 0, 0),
    )
  let #(state, _) = remote(state, Set("/b", "k", json.int(1)), meta(1, 2, 1, 0))
  let #(state, events) =
    remote(state, DeleteSubDirectory("/", "b"), meta(1, 3, 2, 0))
  events |> expect.to_equal([SubDirectoryDeleted("/b", False), Disposed("/b")])
  directory_kernel.has_subdirectory(state, "/", "b") |> expect.to_be_false()
}

pub fn issue46_local_delete_disposes_pending_descendants_once_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(1, 1, 0, 0))
  let #(state, _, _, _) = create_sub(state, "/a", "nested")
  let #(state, _, _, _) = create_sub(state, "/a/nested", "leaf")
  let #(state, _, _, _) = create_sub(state, "/a", "hidden")
  let #(state, _, _, _) =
    local_sub(directory_kernel.delete_subdirectory(state, "/a", "hidden"))
  let #(state, _, _, _) = create_sub(state, "/a", "disposed")
  let #(state, _) =
    remote(state, CreateSubDirectory("/a", "disposed"), meta(1, 2, 1, 0))
  let #(state, events) =
    remote(state, DeleteSubDirectory("/a", "disposed"), meta(1, 3, 2, 0))
  events
  |> expect.to_equal([
    SubDirectoryDeleted("/a/disposed", False),
    Disposed("/a/disposed"),
  ])
  let #(state, events, _, id) =
    local_sub(directory_kernel.delete_subdirectory(state, "/", "a"))
  events
  |> expect.to_equal([
    SubDirectoryDeleted("/a", True),
    Disposed("/a/nested/leaf"),
    Disposed("/a/nested"),
    Disposed("/a"),
  ])
  directory_kernel.get_working_directory(state, "/a/nested/leaf")
  |> expect.to_equal(Error(Nil))
  let #(state, events, operation, _) =
    local_sub(directory_kernel.delete_subdirectory(state, "/", "a"))
  events |> expect.to_equal([])
  operation |> expect.to_equal(None)
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, DeleteSubDirectory("/", "a"), id)
  events
  |> expect.to_equal([
    Undisposed("/a"),
    Undisposed("/a/nested"),
    Undisposed("/a/nested/leaf"),
    SubDirectoryCreated("/a", True),
  ])
  directory_kernel.subdirectories(state, "/a") |> expect.to_equal(["nested"])
}

pub fn issue46_remote_delete_disposes_aliased_descendants_once_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(1, 1, 0, 0))
  let #(state, _) =
    remote(state, CreateSubDirectory("/a", "sequenced"), meta(1, 2, 1, 0))
  let #(state, _, _, _) = create_sub(state, "/a", "pending")
  let #(state, _, _, _) = create_sub(state, "/a/pending", "leaf")
  let #(state, _, _, _) = create_sub(state, "/a", "hidden")
  let #(state, _, _, _) =
    local_sub(directory_kernel.delete_subdirectory(state, "/a", "hidden"))
  let #(state, _, _, _) = create_sub(state, "/a", "disposed")
  let #(state, _) =
    remote(state, CreateSubDirectory("/a", "disposed"), meta(1, 3, 2, 0))
  let #(state, events) =
    remote(state, DeleteSubDirectory("/a", "disposed"), meta(1, 4, 3, 0))
  events
  |> expect.to_equal([
    SubDirectoryDeleted("/a/disposed", False),
    Disposed("/a/disposed"),
  ])
  let #(state, events) =
    remote(state, DeleteSubDirectory("/", "a"), meta(1, 5, 4, 0))
  events
  |> expect.to_equal([
    SubDirectoryDeleted("/a", False),
    Disposed("/a/sequenced"),
    Disposed("/a/pending/leaf"),
    Disposed("/a/pending"),
    Disposed("/a"),
  ])
  directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_false()
  let #(state, events) =
    remote(state, DeleteSubDirectory("/", "a"), meta(1, 6, 5, 0))
  events |> expect.to_equal([])
  let #(_, events, operation, _) =
    local_sub(directory_kernel.delete_subdirectory(state, "/", "a"))
  events |> expect.to_equal([])
  operation |> expect.to_equal(None)
}

pub fn issue46_remote_delete_masked_by_local_delete_is_silent_test() -> Nil {
  let #(state, _) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "a"),
      meta(1, 1, 0, 0),
    )
  let #(state, _, _, _) = create_sub(state, "/a", "pending")
  let #(state, events, _, _) =
    local_sub(directory_kernel.delete_subdirectory(state, "/", "a"))
  events
  |> expect.to_equal([
    SubDirectoryDeleted("/a", True),
    Disposed("/a/pending"),
    Disposed("/a"),
  ])
  let #(state, events) =
    remote(state, DeleteSubDirectory("/", "a"), meta(1, 2, 1, 0))
  events |> expect.to_equal([])
  directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_false()
}

// ─── ordering ────────────────────────────────────────────────────────────────

pub fn acknowledged_children_before_unacked_local_test() -> Nil {
  // Remote create of "z" (acked, sequence_number 1); local create of "a"
  // (unacked sequence_number -1).
  let #(state, _) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "z"),
      meta(1, 1, 0, 0),
    )
  let #(state, _, _, _) = create_sub(state, "/", "a")
  // Acknowledged "z" sorts before unacked-local "a" despite name order.
  directory_kernel.subdirectories(state, "/") |> expect.to_equal(["z", "a"])
}

pub fn lower_sequence_number_first_test() -> Nil {
  let #(state, _) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "y"),
      meta(1, 2, 0, 0),
    )
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "x"), meta(1, 1, 0, 0))
  // x has lower sequence_number (1) than y (2), so it sorts first.
  directory_kernel.subdirectories(state, "/") |> expect.to_equal(["x", "y"])
}

// ─── summary round-trip ──────────────────────────────────────────────────────

pub fn summary_round_trip_test() -> Nil {
  let state = directory_kernel.new()
  let #(state, _) = remote(state, Set("/", "k", json.int(1)), meta(1, 1, 0, 0))
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(1, 2, 0, 0))
  let #(state, _) = remote(state, Set("/a", "n", json.int(5)), meta(1, 3, 2, 0))

  let loaded =
    directory_kernel.from_summary(directory_kernel.summary_tree(state))
  directory_kernel.get(loaded, "/", "k") |> expect.to_equal(Ok(json.int(1)))
  directory_kernel.get(loaded, "/a", "n") |> expect.to_equal(Ok(json.int(5)))
  directory_kernel.subdirectories(loaded, "/") |> expect.to_equal(["a"])
}

// ─── stale instance filter (D12) ─────────────────────────────────────────────

pub fn stale_operation_ignored_after_delete_recreate_test() -> Nil {
  // Client sees: create /a (seq1 by client 1), then it is deleted (seq2),
  // then recreated (seq3 by client 2). A late set operation authored by client
  // 1 with refSeq=1 (before the recreate at seq3) targets the OLD instance and
  // must be ignored.
  let state = directory_kernel.new()
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(1, 1, 0, 0))
  let #(state, _) =
    remote(state, DeleteSubDirectory("/", "a"), meta(1, 2, 1, 0))
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(2, 3, 0, 0))
  // Stale set: author 1 (not a creator of the new instance), refSeq 1 < 3.
  let #(state, events) =
    remote(state, Set("/a", "k", json.int(99)), meta(1, 4, 1, 0))
  events |> expect.to_equal([])
  directory_kernel.get(state, "/a", "k") |> expect.to_equal(Error(Nil))
}

pub fn fresh_operation_applies_after_recreate_test() -> Nil {
  let state = directory_kernel.new()
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(1, 1, 0, 0))
  let #(state, _) =
    remote(state, DeleteSubDirectory("/", "a"), meta(1, 2, 1, 0))
  let #(state, _) =
    remote(state, CreateSubDirectory("/", "a"), meta(2, 3, 0, 0))
  // Fresh set: refSeq 3 >= create sequence_number 3, so it applies even from a
  // non-creator.
  let #(state, _) =
    remote(state, Set("/a", "k", json.int(99)), meta(1, 4, 3, 0))
  directory_kernel.get(state, "/a", "k") |> expect.to_equal(Ok(json.int(99)))
}

// ─── rollback ────────────────────────────────────────────────────────────────

pub fn rollback_set_reverts_test() -> Nil {
  let #(state, _, id) = set(directory_kernel.new(), "/", "k", 1)
  case directory_kernel.rollback(state, Set("/", "k", json.int(1)), id) {
    Ok(#(state, events)) -> {
      directory_kernel.get(state, "/", "k") |> expect.to_equal(Error(Nil))
      events
      |> expect.to_equal([ValueChanged("/", "k", Some(json.int(1)), True)])
    }
    Error(_) -> panic as "rollback should succeed"
  }
}

pub fn issue46_rollback_set_reports_value_before_each_undo_test() -> Nil {
  let #(state, _) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "a"),
      meta(1, 1, 0, 0),
    )
  let #(state, _) = remote(state, Set("/a", "k", json.int(1)), meta(1, 2, 1, 0))
  let #(state, _, first) = set(state, "/a", "k", 2)
  let #(state, _, second) = set(state, "/a", "k", 3)
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, Set("/a", "k", json.int(3)), second)
  events |> expect.to_equal([ValueChanged("/a", "k", Some(json.int(3)), True)])
  directory_kernel.get(state, "/a", "k") |> expect.to_equal(Ok(json.int(2)))
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, Set("/a", "k", json.int(2)), first)
  events |> expect.to_equal([ValueChanged("/a", "k", Some(json.int(2)), True)])
  directory_kernel.get(state, "/a", "k") |> expect.to_equal(Ok(json.int(1)))
}

pub fn issue46_rollback_storage_delete_reports_absent_previous_test() -> Nil {
  let #(state, _, _) = set(directory_kernel.new(), "/", "k", 1)
  let #(state, _, id) = local(directory_kernel.delete(state, "/", "k"))
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, Delete("/", "k"), id)
  events |> expect.to_equal([ValueChanged("/", "k", None, True)])
  directory_kernel.get(state, "/", "k") |> expect.to_equal(Ok(json.int(1)))
  let #(state, _, id) = local(directory_kernel.delete(state, "/", "missing"))
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, Delete("/", "missing"), id)
  events |> expect.to_equal([])
  directory_kernel.get(state, "/", "missing") |> expect.to_equal(Error(Nil))
}

pub fn issue46_rollback_clear_notifies_restored_keys_in_order_test() -> Nil {
  let #(state, _) =
    remote(
      directory_kernel.new(),
      CreateSubDirectory("/", "a"),
      meta(1, 1, 0, 0),
    )
  let #(state, _) =
    remote(state, Set("/a", "sequenced", json.int(1)), meta(1, 2, 1, 0))
  let #(state, _, _) = set(state, "/a", "pending", 2)
  let #(state, _, _) = set(state, "/a", "deleted", 3)
  let #(state, _, _) = local(directory_kernel.delete(state, "/a", "deleted"))
  let #(state, _, id) = local(directory_kernel.clear(state, "/a"))
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, directory_kernel.Clear("/a"), id)
  events
  |> expect.to_equal([
    ValueChanged("/a", "sequenced", None, True),
    ValueChanged("/a", "pending", None, True),
  ])
  directory_kernel.entries(state, "/a")
  |> expect.to_equal([#("sequenced", json.int(1)), #("pending", json.int(2))])
  let #(state, _, id) = local(directory_kernel.clear(state, "/a"))
  let #(state, _, later) = local(directory_kernel.clear(state, "/a"))
  let assert Ok(#(state, events)) =
    directory_kernel.rollback(state, directory_kernel.Clear("/a"), later)
  events |> expect.to_equal([])
  directory_kernel.entries(state, "/a") |> expect.to_equal([])
  let assert Ok(#(_, events)) =
    directory_kernel.rollback(state, directory_kernel.Clear("/a"), id)
  events
  |> expect.to_equal([
    ValueChanged("/a", "sequenced", None, True),
    ValueChanged("/a", "pending", None, True),
  ])
}

pub fn rollback_create_disposes_test() -> Nil {
  let #(state, _, _, id) = create_sub(directory_kernel.new(), "/", "a")
  case directory_kernel.rollback(state, CreateSubDirectory("/", "a"), id) {
    Ok(#(state, events)) -> {
      directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_false()
      expect.to_be_true(list.contains(events, Disposed("/a")))
    }
    Error(_) -> panic as "rollback should succeed"
  }
}

pub fn rollback_delete_reexposes_tree_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  let state = ack(state, CreateSubDirectory("/", "a"), meta(0, 1, 0, 0))
  let #(state, _, _) = set(state, "/a", "k", 3)
  // client_sequence_number must carry the set's message id (1): acks match
  // pending by id.
  let state = ack(state, Set("/a", "k", json.int(3)), meta(0, 2, 1, 1))
  let #(state, _, _, id) =
    local_sub(directory_kernel.delete_subdirectory(state, "/", "a"))
  directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_false()
  case directory_kernel.rollback(state, DeleteSubDirectory("/", "a"), id) {
    Ok(#(state, events)) -> {
      directory_kernel.has_subdirectory(state, "/", "a") |> expect.to_be_true()
      directory_kernel.get(state, "/a", "k")
      |> expect.to_equal(Ok(json.int(3)))
      expect.to_be_true(list.contains(events, Undisposed("/a")))
    }
    Error(_) -> panic as "rollback should succeed"
  }
}

// ─── invariants ──────────────────────────────────────────────────────────────

pub fn invariants_hold_after_operations_test() -> Nil {
  let #(state, _, _, _) = create_sub(directory_kernel.new(), "/", "a")
  let #(state, _, _) = set(state, "/a", "k", 1)
  let #(state, _, _, _) = create_sub(state, "/a", "b")
  directory_kernel.check_invariants(state) |> expect.to_equal(Ok(Nil))
}
