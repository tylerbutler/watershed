//// A stateful client-transform kernel over the pure json0 algebra in
//// `json_ot.gleam`. It runs on the central sequencer of watershed. The
//// discipline is the same as in `map_kernel.gleam`. There is no process and
//// there are no side effects. Every operation returns the new state with the
//// events that it produced. The runtime actor owns the sequencing, which is
//// the SN, the RSN, and the FIFO ack matching. The kernel assumes only that
//// the acks arrive in submission order.
////
//// ## One operation in flight (the Wave and ShareDB client model)
////
//// floodgate never transforms, because the sequencer does not know the
//// kernels. It broadcasts an operation without a change, with the reference
//// sequence number (RSN) that the author wrote it against. A receiver must
//// thus transform that operation past every operation that sequenced in the
//// window `(operation.reference_sequence_number, operation.sequence_number)`,
//// because the author did not see those operations.
////
//// For the context to stay consistent, no earlier unacked operation of the
//// same author can come before the incoming operation in that window. If one
//// does, the context of the incoming operation already contains operations
//// that the window replay does not contain. This is the dOPT hazard.
////
//// This kernel prevents that condition. It keeps one operation **in flight**
//// at most. The `pending` field holds that operation, which is written against
//// `sequenced`. The same field composes every optimistic edit that follows
//// into one buffer, and the kernel releases that buffer onto the wire only
//// when the server acks the operation that is already there. The previous
//// operation of a client is always acked before the client sends the next one,
//// so no window contains an operation from the same author. It is thus correct
//// to transform an incoming operation past *every* logged operation in its
//// window.
////
//// `side` comes from the sequence order, not from an identity. The operation
//// with the larger sequence number is `Rgt`, and the other operation is `Lft`.
//// A pending local operation has no sequence number yet, but it always
//// sequences after every operation that the kernel processes now, so it is
//// always `Rgt`. Every replica reads one total order, so every replica breaks
//// the same insert-at-the-same-index tie in the same way, and TP1 convergence
//// holds. The module doc of `ot_client` describes why an identity does not
//// work here.

import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import watershed/json_ot.{
  type JsonValue, type Operation, type PathKey, type Side, Lft, Rgt,
}
import watershed/ot_client.{LogEntry}

type HistoryContext {
  HistoryContext(
    path: List(PathKey),
    document: JsonValue,
    unknown: List(List(PathKey)),
  )
}

/// A sequenced operation that the kernel keeps for the concurrency window. The
/// kernel already transformed it into the context that it was applied in, which
/// is the head context at its `sequence_number`. This is an alias for the
/// shared log-entry shape of `ot_client`, with the `Operation` type of json0.
type LogEntry =
  ot_client.LogEntry(Operation)

/// The server-confirmed document, the concurrency-window `log`, and the
/// unacknowledged local edits.
pub type JsonOtState {
  JsonOtState(
    /// The server-confirmed document, with every sequenced operation applied in
    /// order.
    sequenced: JsonValue,
    /// The sequenced operations in head context, oldest first. The kernel keeps
    /// an operation while a future `(reference_sequence_number,
    /// sequence_number)` window can contain it, which is while `sequence_number
    /// > MSN`.
    log: List(LogEntry),
    /// The unacknowledged local edits. `ot_client.InFlight` holds the one
    /// operation on the wire, which the kernel rebases as the remote operations
    /// arrive. `ot_client.InFlightAndBuffered` also holds the optimistic edits
    /// that the client wrote after it sent that operation, composed into one
    /// operation. The kernel releases the buffer as the next operation on the
    /// wire on an ack.
    pending: ot_client.Pending(Operation),
    /// A buffer that an ack released onto the wire, which waits to be sent.
    /// `take_outbound` removes it. The runtime cannot send it
    /// immediately, because it processes an ack while it reads a sequenced
    /// message. The value is `None` when there is nothing to send.
    outbound: Option(JsonOtWireOperation),
    window_floor: Int,
    head_sequence_number: Int,
  )
}

/// An operation in its wire form: the components with the reference sequence
/// number that the author wrote them against. The receiver needs that number to
/// rebuild its concurrency window. The sequencer envelope supplies `author` and
/// `sequence_number`.
pub type JsonOtWireOperation {
  JsonOtWireOperation(reference_sequence_number: Int, components: Operation)
}

/// The kernel emits this event when the observable document changes. There is
/// one event for each operation component.
pub type JsonOtEvent {
  DocumentChanged(path: List(PathKey), local: Bool)
}

pub type KernelError {
  /// An ack arrived with nothing in flight.
  UnexpectedAck(detail: String)
  /// The pure algebra refused an apply or a transform, for example for a bad
  /// path or a bad value.
  OtFailure(error: json_ot.OtError)
  /// Saved numeric-add history requires owner-approved recovery.
  UnsupportedHistory(instruction: String)
  UnsupportedWindow(detail: String)
}

// ─────────────────────────────────────────────────────────────────────────────
// Construction / summary round-trip
// ─────────────────────────────────────────────────────────────────────────────

/// A new kernel over an empty object document.
pub fn new() -> JsonOtState {
  from_value(json_ot.VObject([]))
}

/// A new kernel with an initial document value.
pub fn from_value(document: JsonValue) -> JsonOtState {
  JsonOtState(
    sequenced: document,
    log: [],
    pending: ot_client.Idle,
    outbound: None,
    window_floor: 0,
    head_sequence_number: 0,
  )
}

/// Load a state that contains sequenced data only, from a stored summary. A
/// summary never contains a local edit, and the concurrency window starts
/// empty.
pub fn from_summary(document: JsonValue) -> JsonOtState {
  from_value(document)
}

/// The confirmed document that a summary captures. It contains the sequenced
/// data only, and no local edit.
pub fn summary(state: JsonOtState) -> JsonValue {
  state.sequenced
}

pub fn snapshot(state: JsonOtState) -> ot_client.Window(JsonValue, Operation) {
  ot_client.Window(
    state.sequenced,
    state.window_floor,
    state.head_sequence_number,
    state.log,
  )
}

pub fn from_window(
  window: ot_client.Window(JsonValue, Operation),
) -> Result(JsonOtState, KernelError) {
  use _ <- result.try(
    ot_client.validate_window(window) |> result.map_error(UnsupportedWindow),
  )
  let state =
    JsonOtState(
      ..from_value(window.document),
      log: window.history,
      window_floor: window.window_floor,
      head_sequence_number: window.head_sequence_number,
    )
  use _ <- result.try(validate_state(state))
  use _ <- result.try(
    list.try_fold(
      list.reverse(window.history),
      [HistoryContext([], window.document, [])],
      fn(context, entry) {
        list.try_fold(
          list.reverse(entry.operation),
          context,
          reverse_history_component,
        )
      },
    ),
  )
  Ok(state)
}

fn reverse_history_component(
  context: List(HistoryContext),
  component: json_ot.Component,
) -> Result(List(HistoryContext), KernelError) {
  use context <- result.try(
    list.try_fold(context, [], fn(previous, subtree) {
      use subtrees <- result.try(reverse_history_subtree(subtree, component))
      Ok(list.append(subtrees, previous))
    }),
  )
  let preimage = case component.object_delete, component.list_delete {
    Some(value), _ | _, Some(value) -> Some(value)
    _, _ -> None
  }
  case preimage {
    None -> Ok(context)
    Some(value) -> {
      case
        list.any(context, fn(subtree) {
          history_context_knows(subtree, component.path)
        })
      {
        True -> Ok(context)
        False ->
          Ok([
            HistoryContext(component.path, value, []),
            ..list.filter(context, fn(subtree) {
              !path_contains(component.path, subtree.path)
            })
          ])
      }
    }
  }
}

fn reverse_history_subtree(
  subtree: HistoryContext,
  component: json_ot.Component,
) -> Result(List(HistoryContext), KernelError) {
  case
    subtree.path == component.path,
    component.list_insert,
    component.list_delete,
    component.list_move
  {
    True, Some(inserted), _, _ -> {
      use inserted <- result.try(mask_history_paths(inserted, subtree.unknown))
      use _ <- result.try(check_history_preimage(subtree.document, inserted))
      Ok([])
    }
    True, _, Some(_), _ | True, _, _, Some(_) -> {
      use inverse <- result.try(invert([component]))
      project_history_context(subtree, inverse)
    }
    _, _, _, _ -> reverse_relative_subtree(subtree, component)
  }
}

fn reverse_relative_subtree(
  subtree: HistoryContext,
  component: json_ot.Component,
) -> Result(List(HistoryContext), KernelError) {
  let HistoryContext(path, document, unknown) = subtree
  case path_contains(path, component.path) {
    True -> {
      let relative =
        json_ot.Component(
          ..component,
          path: list.drop(component.path, list.length(path)),
        )
      case list.any(unknown, fn(hole) { path_contains(hole, relative.path) }) {
        True -> Ok([subtree])
        False -> {
          use inverse <- result.try(invert([relative]))
          use masked_inverse <- result.try(
            list.try_map(inverse, fn(edit) {
              let holes =
                list.filter(unknown, fn(hole) { path_contains(edit.path, hole) })
                |> list.map(fn(hole) { list.drop(hole, list.length(edit.path)) })
              use object_delete <- result.try(mask_history_preimage(
                edit.object_delete,
                holes,
              ))
              use list_delete <- result.try(mask_history_preimage(
                edit.list_delete,
                holes,
              ))
              Ok(
                json_ot.Component(
                  ..edit,
                  object_delete: object_delete,
                  list_delete: list_delete,
                ),
              )
            }),
          )
          use previous <- result.try(apply_operation(document, masked_inverse))
          use after <- result.try(apply_operation(previous, [relative]))
          let changed_holes = case
            relative.object_insert,
            relative.list_insert
          {
            Some(_), _ | _, Some(_) ->
              list.filter(unknown, fn(hole) {
                path_contains(relative.path, hole)
              })
            _, _ -> []
          }
          use after <- result.try(mask_history_paths(after, changed_holes))
          use _ <- result.try(check_history_preimage(after, document))
          use unknown <- result.try(project_unknown_history_paths(
            unknown,
            inverse,
          ))
          let unknown = case component.object_delete, component.list_delete {
            Some(_), _ | _, Some(_) ->
              list.filter(unknown, fn(hole) {
                !path_contains(relative.path, hole)
              })
            _, _ -> unknown
          }
          // Keep ancestor contents and exclude only the unknown overwritten slot.
          case component.object_insert, component.object_delete, relative.path {
            Some(_), None, [] -> Ok([])
            Some(_), None, _ ->
              Ok([
                HistoryContext(
                  path,
                  previous,
                  add_unknown_history_path(unknown, relative.path),
                ),
              ])
            _, _, _ -> Ok([HistoryContext(path, previous, unknown)])
          }
        }
      }
    }
    False -> {
      case path_contains(component.path, path) {
        True -> {
          let inserted = case component.object_insert, component.list_insert {
            Some(value), _ | _, Some(value) -> Some(value)
            _, _ -> None
          }
          use _ <- result.try(case inserted {
            Some(value) -> {
              let relative = list.drop(path, list.length(component.path))
              use value <- result.try(mask_history_paths(
                value,
                list.map(unknown, fn(hole) { list.append(relative, hole) }),
              ))
              let deletion = case list.last(relative) {
                Ok(json_ot.Index(_)) -> json_ot.list_delete(relative, document)
                _ -> json_ot.object_delete(relative, document)
              }
              apply_operation(value, [deletion])
              |> result.map(fn(_) { Nil })
            }
            None -> {
              case component.object_delete {
                Some(_) ->
                  Error(UnsupportedWindow(
                    "JSON history deletes a known subtree",
                  ))
                None -> Ok(Nil)
              }
            }
          })
          use inverse <- result.try(invert([component]))
          project_history_context(subtree, inverse)
        }
        False ->
          case
            component.list_insert,
            component.list_delete,
            component.list_move
          {
            None, None, None -> Ok([subtree])
            _, _, _ -> {
              use inverse <- result.try(invert([component]))
              project_history_context(subtree, inverse)
            }
          }
      }
    }
  }
}

fn mask_history_preimage(
  preimage: Option(JsonValue),
  unknown: List(List(PathKey)),
) -> Result(Option(JsonValue), KernelError) {
  case preimage {
    None -> Ok(None)
    Some(value) -> mask_history_paths(value, unknown) |> result.map(Some)
  }
}

fn mask_history_paths(
  document: JsonValue,
  unknown: List(List(PathKey)),
) -> Result(JsonValue, KernelError) {
  case unknown {
    [] -> Ok(document)
    _ -> mask_history_path(document, unknown)
  }
}

fn mask_history_path(
  document: JsonValue,
  paths: List(List(PathKey)),
) -> Result(JsonValue, KernelError) {
  use groups <- result.try(
    list.try_fold(paths, dict.new(), fn(groups, path) {
      case path {
        [] ->
          Error(UnsupportedWindow(
            "JSON history path does not match known content",
          ))
        [key, ..rest] -> {
          let children = dict.get(groups, key) |> result.unwrap([])
          Ok(dict.insert(groups, key, [rest, ..children]))
        }
      }
    }),
  )
  case document {
    json_ot.VObject(members) -> {
      use masked <- result.try(
        list.try_fold(members, #([], groups, dict.new()), fn(acc, member) {
          let #(members, missing, masked_children) = acc
          let key = json_ot.Key(member.0)
          case dict.get(groups, key) {
            Error(_) -> Ok(#([member, ..members], missing, masked_children))
            Ok([[]]) ->
              Ok(#(members, dict.delete(missing, key), masked_children))
            Ok(paths) ->
              // Reuse the first masked parent for duplicate keys.
              case dict.get(masked_children, key) {
                Ok(child) ->
                  Ok(#(
                    [#(member.0, child), ..members],
                    missing,
                    masked_children,
                  ))
                Error(_) -> {
                  use child <- result.try(mask_history_path(member.1, paths))
                  Ok(#(
                    [#(member.0, child), ..members],
                    dict.delete(missing, key),
                    dict.insert(masked_children, key, child),
                  ))
                }
              }
          }
        }),
      )
      let #(members, missing, _) = masked
      case
        list.all(dict.to_list(missing), fn(group) {
          case group {
            #(json_ot.Key(_), [[]]) -> True
            _ -> False
          }
        })
      {
        True -> Ok(json_ot.VObject(list.reverse(members)))
        False -> Error(UnsupportedWindow("JSON history omits a known ancestor"))
      }
    }
    json_ot.VArray(values) -> {
      use masked <- result.try(
        list.try_fold(values, #([], groups, 0), fn(acc, value) {
          let #(values, groups, index) = acc
          let key = json_ot.Index(index)
          case dict.get(groups, key) {
            Error(_) -> Ok(#([value, ..values], groups, index + 1))
            Ok(children) -> {
              use value <- result.try(mask_history_path(value, children))
              Ok(#([value, ..values], dict.delete(groups, key), index + 1))
            }
          }
        }),
      )
      let #(values, missing, _) = masked
      case dict.size(missing) == 0 {
        True -> Ok(json_ot.VArray(list.reverse(values)))
        False ->
          Error(UnsupportedWindow("JSON history omits a known array position"))
      }
    }
    _ ->
      Error(UnsupportedWindow("JSON history path does not match known content"))
  }
}

fn history_context_knows(context: HistoryContext, path: List(PathKey)) -> Bool {
  let relative = list.drop(path, list.length(context.path))
  path_contains(context.path, path)
  && !list.any(context.unknown, fn(hole) {
    path_contains(hole, relative) || path_contains(relative, hole)
  })
}

fn add_unknown_history_path(
  unknown: List(List(PathKey)),
  path: List(PathKey),
) -> List(List(PathKey)) {
  case list.any(unknown, fn(parent) { path_contains(parent, path) }) {
    True -> unknown
    False -> [
      path,
      ..list.filter(unknown, fn(child) { !path_contains(path, child) })
    ]
  }
}

fn project_history_context(
  context: HistoryContext,
  inverse: Operation,
) -> Result(List(HistoryContext), KernelError) {
  project_history_path(context.path, inverse)
  |> result.map(fn(paths) {
    list.map(paths, fn(path) { HistoryContext(..context, path: path) })
  })
}

fn project_unknown_history_paths(
  unknown: List(List(PathKey)),
  inverse: Operation,
) -> Result(List(List(PathKey)), KernelError) {
  case
    list.any(inverse, fn(edit) {
      edit.list_insert != None
      || edit.list_delete != None
      || edit.list_move != None
    })
  {
    False -> Ok(unknown)
    True -> {
      // Structural transforms preserve distinct surviving paths.
      list.try_fold(unknown, [], fn(paths, hole) {
        case list.any(inverse, fn(edit) { history_path_moves(hole, edit) }) {
          False -> Ok([hole, ..paths])
          True -> {
            use projected <- result.try(project_history_path(hole, inverse))
            Ok(list.append(projected, paths))
          }
        }
      })
    }
  }
}

fn history_path_moves(path: List(PathKey), edit: json_ot.Component) -> Bool {
  case list.last(edit.path) {
    Ok(json_ot.Index(index)) -> {
      let parent = list.take(edit.path, list.length(edit.path) - 1)
      case path_contains(parent, path), list.drop(path, list.length(parent)) {
        True, [json_ot.Index(position), ..] ->
          case edit.list_move, edit.list_insert, edit.list_delete {
            Some(target), _, _ ->
              case index < target {
                True -> position >= index && position <= target
                False -> position >= target && position <= index
              }
            _, Some(_), Some(_) -> position == index
            _, Some(_), _ | _, _, Some(_) -> position >= index
            _, _, _ -> False
          }
        _, _ -> False
      }
    }
    _ -> False
  }
}

fn project_history_path(
  path: List(PathKey),
  inverse: Operation,
) -> Result(List(List(PathKey)), KernelError) {
  // The probe tracks only the path. It is not stored or sent.
  use projected <- result.try(transform(
    [
      json_ot.object_insert(
        list.append(path, [json_ot.Key("__history_context")]),
        json_ot.VNull,
      ),
    ],
    inverse,
    Rgt,
  ))
  list.try_map(projected, fn(component) {
    case list.last(component.path) {
      Ok(json_ot.Key("__history_context")) ->
        Ok(list.take(component.path, list.length(component.path) - 1))
      _ ->
        Error(UnsupportedWindow("JSON history cannot project its context path"))
    }
  })
}

fn path_contains(parent: List(PathKey), path: List(PathKey)) -> Bool {
  list.take(path, list.length(parent)) == parent
}

fn check_history_preimage(
  actual: JsonValue,
  expected: JsonValue,
) -> Result(Nil, KernelError) {
  apply_operation(actual, [json_ot.object_delete([], expected)])
  |> result.map(fn(_) { Nil })
}

/// Build a send from the current rebased operation, not a cached wire body.
pub fn pending_wire(
  state: JsonOtState,
  reference: Int,
) -> Option(JsonOtWireOperation) {
  ot_client.in_flight(state.pending)
  |> result.map(JsonOtWireOperation(reference, _))
  |> option.from_result
}

// ─────────────────────────────────────────────────────────────────────────────
// Reads
// ─────────────────────────────────────────────────────────────────────────────

/// The optimistic document: `sequenced` with the operation on the wire applied,
/// and then the buffered edits.
pub fn view(state: JsonOtState) -> Result(JsonValue, KernelError) {
  use _ <- result.try(validate_state(state))
  case state.pending {
    ot_client.Idle -> Ok(state.sequenced)
    ot_client.InFlight(operation) -> apply_operation(state.sequenced, operation)
    ot_client.InFlightAndBuffered(operation, buffered) -> {
      use after_operation <- result.try(apply_operation(
        state.sequenced,
        operation,
      ))
      apply_operation(after_operation, buffered)
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Pure re-exports (KernelError-wrapped) shared by local + remote paths
// ─────────────────────────────────────────────────────────────────────────────

/// Apply an operation to a document. This is json0 J2 to J4.
pub fn apply_operation(
  document: JsonValue,
  operation: Operation,
) -> Result(JsonValue, KernelError) {
  json_ot.apply(document, operation) |> result.map_error(OtFailure)
}

/// Transform `a` past `b` for the supplied side. This is json0 J5 to J8, and
/// it holds TP1.
pub fn transform(
  a: Operation,
  b: Operation,
  side: Side,
) -> Result(Operation, KernelError) {
  json_ot.transform(a, b, side) |> result.map_error(OtFailure)
}

/// Compose two consecutive operations into one, which is json0 J9. The result
/// applies `b` after `a`.
pub fn compose(a: Operation, b: Operation) -> Result(Operation, KernelError) {
  use _ <- result.try(
    json_ot.validate_operation(a) |> result.map_error(OtFailure),
  )
  use _ <- result.try(
    json_ot.validate_operation(b) |> result.map_error(OtFailure),
  )
  Ok(list.append(a, b))
}

/// Invert an operation with the pre-images that its `od` and `ld` components
/// already carry.
pub fn invert(operation: Operation) -> Result(Operation, KernelError) {
  json_ot.invert(operation) |> result.map_error(OtFailure)
}

// ─────────────────────────────────────────────────────────────────────────────
// Local operations (optimistic apply + outbound operation)
// ─────────────────────────────────────────────────────────────────────────────

/// Write a local edit against the current optimistic view.
///
/// If no operation is in flight, the edit goes on the wire, and the function
/// returns it as a wire operation to send. That operation carries
/// `reference_sequence_number`, which is the last sequence number that the
/// client received.
///
/// If an operation is in flight, the function composes the edit into the buffer
/// and holds it until an ack retires the operation on the wire. One operation
/// is thus on the wire at most. `Ok(#(state, None, events))` means that there
/// is nothing to send yet.
pub fn submit(
  state: JsonOtState,
  components: Operation,
  reference_sequence_number: Int,
) -> Result(
  #(JsonOtState, Option(JsonOtWireOperation), List(JsonOtEvent)),
  KernelError,
) {
  use current <- result.try(view(state))
  use _ <- result.try(apply_operation(current, components))
  use #(pending, to_send) <- result.try(
    ot_client.hold_local(state.pending, components, fn(buffered, edit) {
      compose(buffered, edit)
    }),
  )
  Ok(#(
    JsonOtState(..state, pending: pending),
    option.map(to_send, JsonOtWireOperation(reference_sequence_number, _)),
    events_for(components, True),
  ))
}

// ─────────────────────────────────────────────────────────────────────────────
// Remote operations
// ─────────────────────────────────────────────────────────────────────────────

/// Apply a sequenced operation that another client wrote. `sequence_number` is
/// its sequence number, and `minimum_sequence_number` is the minimum sequence
/// number, which the log garbage collection uses.
///
/// The kernel transforms the operation into head context past every operation
/// that sequenced in `(reference_sequence_number, sequence_number)`. No
/// operation in that window can come from the same author, because one
/// operation is in flight at most, so the window has no gap. The kernel then
/// applies the operation, logs it, and rebases every unacknowledged local edit
/// past it.
///
/// The incoming operation sequenced after every operation in its window, so it
/// is `Rgt` there. It sequenced before the operation on the wire and before the
/// buffer, which are not sequenced yet, so it is `Lft` against each of them.
pub fn apply_remote(
  state: JsonOtState,
  wire: JsonOtWireOperation,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(#(JsonOtState, List(JsonOtEvent)), KernelError) {
  use _ <- result.try(validate_state(state))
  use _ <- result.try(
    case
      wire.reference_sequence_number >= state.window_floor
      && wire.reference_sequence_number < sequence_number
    {
      True -> Ok(Nil)
      False ->
        Error(UnsupportedWindow(
          "operation reference is outside the retained OT window",
        ))
    },
  )
  use _ <- result.try(
    json_ot.validate_operation(wire.components) |> result.map_error(OtFailure),
  )
  use operation_head <- result.try(
    ot_client.to_head_context(
      state.log,
      wire.reference_sequence_number,
      sequence_number,
      wire.components,
      fn(current, e) { transform(current, e.operation, Rgt) },
    ),
  )
  use sequenced <- result.try(apply_operation(state.sequenced, operation_head))
  use #(pending, remote_after_pending) <- result.try(
    ot_client.rebase_pending(
      state.pending,
      operation_head,
      fn(local, remote) { transform(local, remote, Rgt) },
      fn(remote, local) { transform(remote, local, Lft) },
    ),
  )
  let log =
    ot_client.gc_log(
      list.append(state.log, [LogEntry(sequence_number, operation_head)]),
      minimum_sequence_number,
    )
  let state =
    JsonOtState(
      ..state,
      sequenced: sequenced,
      log: log,
      pending: pending,
      window_floor: int_max(state.window_floor, minimum_sequence_number),
      head_sequence_number: sequence_number,
    )
  Ok(#(state, events_for(remote_after_pending, False)))
}

// ─────────────────────────────────────────────────────────────────────────────
// Acks (own operations coming back sequenced)
// ─────────────────────────────────────────────────────────────────────────────

/// Commit the local operation after the server sequences it. That operation is
/// the current operation on the wire, which the kernel already rebased past
/// every concurrent remote operation. The kernel thus applies it to `sequenced`
/// and logs it in head context.
///
/// If there is a buffer, the kernel releases it as the next operation on the
/// wire and puts it in `outbound`, for the runtime to send with
/// `take_outbound`. That operation carries `reference_sequence_number =
/// sequence_number`, because the buffer is expressed against `sequenced` with
/// the acked operation applied. The optimistic view does not change, so the
/// kernel emits no event.
///
/// The `_wire` value that the sequencer echoes is the original operation that
/// the client submitted. The sequencer never transforms, so that value does not
/// equal the rebased operation on the wire. The kernel uses it for the FIFO
/// order only.
pub fn ack_local(
  state: JsonOtState,
  wire: JsonOtWireOperation,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(#(JsonOtState, List(JsonOtEvent)), KernelError) {
  use _ <- result.try(validate_state(state))
  use _ <- result.try(
    json_ot.validate_operation(wire.components) |> result.map_error(OtFailure),
  )
  use in_flight <- result.try(
    ot_client.in_flight(state.pending)
    |> result.replace_error(UnexpectedAck("ack with nothing in flight")),
  )
  use sequenced <- result.try(apply_operation(state.sequenced, in_flight))
  let log =
    ot_client.gc_log(
      list.append(state.log, [LogEntry(sequence_number, in_flight)]),
      minimum_sequence_number,
    )
  // Release the buffer as the next operation on the wire, if there is one.
  let #(pending, to_send) =
    ot_client.promote_buffer(
      state.pending,
      sequence_number,
      JsonOtWireOperation,
    )
  let state =
    JsonOtState(
      ..state,
      sequenced: sequenced,
      log: log,
      pending: pending,
      outbound: to_send,
      window_floor: int_max(state.window_floor, minimum_sequence_number),
      head_sequence_number: sequence_number,
    )
  Ok(#(state, []))
}

/// Take the operation that `ack_local` released onto the wire, which is a
/// buffer that became the new operation on the wire. The function returns the
/// operation to send and empties the pending slot. The result is `None` when
/// there is no such operation. A second call has no more effect.
pub fn take_outbound(
  state: JsonOtState,
) -> #(JsonOtState, Option(JsonOtWireOperation)) {
  let #(outbound, taken) = ot_client.take_pending(state.outbound)
  #(
    JsonOtState(..state, outbound: outbound),
    option.then(taken, fn(_) { pending_wire(state, state.head_sequence_number) }),
  )
}

fn int_max(a: Int, b: Int) -> Int {
  case a > b {
    True -> a
    False -> b
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

fn events_for(operation: Operation, local: Bool) -> List(JsonOtEvent) {
  list.map(operation, fn(component) { DocumentChanged(component.path, local) })
}

fn validate_state(state: JsonOtState) -> Result(Nil, KernelError) {
  use _ <- result.try(
    list.try_map(state.log, fn(entry) {
      json_ot.validate_operation(entry.operation)
      |> result.map_error(fn(error) {
        case error {
          json_ot.UnsupportedInstruction(name) -> UnsupportedHistory(name)
          _ -> OtFailure(error)
        }
      })
    }),
  )
  let pending = case state.pending {
    ot_client.Idle -> []
    ot_client.InFlight(operation) -> [operation]
    ot_client.InFlightAndBuffered(operation, buffered) -> [operation, buffered]
  }
  let operations = case state.outbound {
    option.None -> pending
    option.Some(wire) -> [wire.components, ..pending]
  }
  use _ <- result.try(
    list.try_map(operations, fn(operation) {
      json_ot.validate_operation(operation) |> result.map_error(OtFailure)
    }),
  )
  Ok(Nil)
}
