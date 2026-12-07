//// The generic client-transform substrate that the operational transform (OT)
//// kernels share. Those kernels run on the central sequencer of watershed,
//// which does not transform. This module was extracted from
//// `json_ot_kernel.gleam`, so that another kernel can use the same mechanics
//// without a copy of them.
////
//// Every helper here is parameterized over the concrete operation type, the
//// concrete error type, and the `transform` callback of the kernel. This
//// module knows nothing about the component shape of json0, or of any other
//// algebra. It also does not put the kernel state into a generic container.
//// Each kernel keeps its own concrete state record, wire type, event type, and
//// error type. It uses only the mechanics below.
////
//// ## One operation in flight (the Wave and ShareDB client model)
////
//// The sequencer never transforms. It broadcasts an operation without a
//// change, with the reference sequence number (RSN) that the author wrote it
//// against. A receiver must thus transform that operation past every operation
//// that sequenced in the window `(operation.reference_sequence_number,
//// operation.sequence_number)`, because the author did not see those
//// operations.
////
//// For the context to stay consistent, no earlier unacked operation of the
//// same author can come before the incoming operation in that window. If one
//// does, the context of the incoming operation already contains operations
//// that the window replay does not contain. This is the dOPT hazard.
////
//// A kernel prevents this condition. It keeps one operation **in flight** at
//// most, and it composes the later optimistic edits into a buffer that it
//// releases only on an ack. The module doc of `json_ot_kernel` describes the
//// full procedure. `to_head_context` and `rebase_pending` below depend on that
//// invariant: the window that they fold over has no gap, because it contains
//// no entry from the same author.
////
//// ## The transform side comes from the sequence order
////
//// A transform of two concurrent operations needs a tie-break, which the
//// algebras here call the `Side`. Every replica must give the same side to the
//// same pair of operations, or the replicas do not converge.
////
//// The tie-break is the sequence order: **the operation with the larger
//// sequence number is the later operation**, and the other operation is the
//// earlier operation. Each kernel maps those two roles onto the `Side` values
//// of its own algebra. The sequencer supplies one total order to every
//// replica, so this rule is the same at every replica, and it needs no
//// identity.
////
//// The rule holds for a pending local operation, which has no sequence number
//// yet. A client receives the sequenced stream in order, so an operation that
//// the client did not send, or did send but is not acked, always sequences
//// after every operation that the client processes now. A pending operation is
//// thus always the later operation.
////
//// An identity is not usable for this tie-break. The client id of a replica
//// changes on a reconnect, so an operation can go on the wire under one id
//// after the author already rebased it under another id. The two replicas then
//// give opposite sides to the same pair, and the document forks.

import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

// ─────────────────────────────────────────────────────────────────────────────
// Concurrency-window transform
// ─────────────────────────────────────────────────────────────────────────────

/// A sequenced operation that the kernel keeps for the concurrency window. The
/// kernel already transformed it into the context that it was applied in, which
/// is the head context at its `sequence_number`.
pub type LogEntry(operation) {
  LogEntry(sequence_number: Int, operation: operation)
}

/// The confirmed document and its complete retained transform window.
pub type Window(document, operation) {
  Window(
    document: document,
    window_floor: Int,
    head_sequence_number: Int,
    history: List(LogEntry(operation)),
  )
}

/// Check the window positions. Channel sequence positions can be sparse.
pub fn validate_window(
  window: Window(document, operation),
) -> Result(Nil, String) {
  use _ <- result.try(
    case
      window.window_floor >= 0
      && window.head_sequence_number >= window.window_floor
    {
      True -> Ok(Nil)
      False -> Error("invalid OT window bounds")
    },
  )
  use _ <- result.try(
    list.try_fold(window.history, window.window_floor, fn(previous, entry) {
      case
        entry.sequence_number > previous
        && entry.sequence_number <= window.head_sequence_number
      {
        True -> Ok(entry.sequence_number)
        False -> Error("OT history positions must increase within the window")
      }
    }),
  )
  Ok(Nil)
}

pub fn capture_window(
  window: Window(document, operation),
  head: Int,
  floor: Int,
) -> Result(Window(document, operation), String) {
  use _ <- result.try(validate_window(window))
  case
    floor >= window.window_floor
    && head >= window.head_sequence_number
    && floor <= head
  {
    True ->
      Ok(Window(window.document, floor, head, gc_log(window.history, floor)))
    False -> Error("required OT history is outside the retained window")
  }
}

pub fn restore_window(
  window: Window(document, operation),
  head: Int,
  floor: Int,
) -> Result(Window(document, operation), String) {
  case window.head_sequence_number == head {
    True -> capture_window(window, head, floor)
    False -> Error("OT window head does not match the document summary")
  }
}

pub fn encode_window(
  window: Window(document, operation),
  encode_document: fn(document) -> Json,
  encode_operation: fn(operation) -> Json,
) -> Json {
  json.object([
    #("formatVersion", json.int(2)),
    #("document", encode_document(window.document)),
    #("windowFloor", json.int(window.window_floor)),
    #("headSequenceNumber", json.int(window.head_sequence_number)),
    #(
      "history",
      json.array(window.history, fn(entry) {
        json.object([
          #("sequenceNumber", json.int(entry.sequence_number)),
          #("operation", encode_operation(entry.operation)),
        ])
      }),
    ),
  ])
}

pub fn window_decoder(
  document: Decoder(document),
  operation: Decoder(operation),
) -> Decoder(Window(document, operation)) {
  use version <- decode.field("formatVersion", decode.int)
  use document <- decode.field("document", document)
  use floor <- decode.field("windowFloor", decode.int)
  use head <- decode.field("headSequenceNumber", decode.int)
  use history <- decode.field(
    "history",
    decode.list({
      use sequence <- decode.field("sequenceNumber", decode.int)
      use operation <- decode.field("operation", operation)
      decode.success(LogEntry(sequence, operation))
    }),
  )
  let window = Window(document, floor, head, history)
  case version == 2, validate_window(window) {
    True, Ok(_) -> decode.success(window)
    _, _ -> decode.failure(window, "valid formatVersion 2 OT window")
  }
}

/// Fold an incoming operation past every logged entry that sequenced inside its
/// `(reference_sequence_number, sequence_number)` window, in sequence_number
/// order. The function uses `transform_against` to advance the operation past
/// each entry. The incoming operation has a larger sequence number than every
/// entry in the window, so the closure of the kernel must give the incoming
/// operation the side of the later operation.
///
/// The one-operation-in-flight invariant means that no entry in the window has
/// the author of the incoming operation. The window thus has no gap, and this
/// function puts the operation into head context.
pub fn to_head_context(
  log: List(LogEntry(operation)),
  reference_sequence_number: Int,
  sequence_number: Int,
  operation: operation,
  transform_against: fn(operation, LogEntry(operation)) ->
    Result(operation, error),
) -> Result(operation, error) {
  log
  |> list.filter(fn(e) {
    e.sequence_number > reference_sequence_number
    && e.sequence_number < sequence_number
  })
  |> list.sort(fn(a, b) { int.compare(a.sequence_number, b.sequence_number) })
  |> list.try_fold(operation, transform_against)
}

// ─────────────────────────────────────────────────────────────────────────────
// Unacknowledged local edits
// ─────────────────────────────────────────────────────────────────────────────

/// The local edits that wait for an acknowledgement.
///
/// A buffered edit exists only behind an operation that is already on the wire.
/// This type states that rule, so a kernel cannot hold a buffer with an empty
/// wire slot.
pub type Pending(operation) {
  /// No local operation waits for an acknowledgement.
  Idle
  /// One operation is on the wire. The operation is written against the
  /// sequenced state.
  InFlight(operation: operation)
  /// One operation is on the wire, and every later local edit is composed into
  /// `buffered`. `buffered` is written against the sequenced state with
  /// `operation` applied.
  InFlightAndBuffered(operation: operation, buffered: operation)
}

/// The operation that is on the wire. The result is `Error(Nil)` when no
/// operation waits for an acknowledgement.
pub fn in_flight(pending: Pending(operation)) -> Result(operation, Nil) {
  case pending {
    Idle -> Error(Nil)
    InFlight(operation) -> Ok(operation)
    InFlightAndBuffered(operation, _) -> Ok(operation)
  }
}

/// The composed local edits that wait behind the operation on the wire. The
/// result is `Error(Nil)` when there is no such edit.
pub fn buffered(pending: Pending(operation)) -> Result(operation, Nil) {
  case pending {
    Idle -> Error(Nil)
    InFlight(_) -> Error(Nil)
    InFlightAndBuffered(_, buffered) -> Ok(buffered)
  }
}

/// Record a local edit. The edit becomes the operation on the wire when the
/// wire slot is free. The edit joins the buffer in every other case, through
/// `compose`. The second element of the result is the operation to send, and it
/// is `None` when the kernel must hold the edit.
pub fn hold_local(
  pending: Pending(operation),
  edit: operation,
  compose: fn(operation, operation) -> Result(operation, error),
) -> Result(#(Pending(operation), Option(operation)), error) {
  case pending {
    Idle -> Ok(#(InFlight(edit), Some(edit)))
    InFlight(operation) -> Ok(#(InFlightAndBuffered(operation, edit), None))
    InFlightAndBuffered(operation, buffered) -> {
      use composed <- result.try(compose(buffered, edit))
      Ok(#(InFlightAndBuffered(operation, composed), None))
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Pending-operation rebase
// ─────────────────────────────────────────────────────────────────────────────

/// Rebase every unacknowledged local operation past an incoming remote
/// operation. The function returns the rebased local operations and the remote
/// operation advanced past all of them. The visible remote event of the kernel
/// must use that advanced operation.
///
/// The kernel rebases the operation on the wire first, and then the buffer,
/// which lives one context deeper. The function advances the remote operation
/// past each layer in that order, so every rebase is well formed.
///
/// A pending local operation sequences after the remote operation, because the
/// client reads the sequenced stream in order. The `rebase_local` closure must
/// thus give the local operation the side of the later operation, and
/// `advance_remote` must give the remote operation the side of the earlier
/// operation.
pub fn rebase_pending(
  pending: Pending(operation),
  remote: operation,
  rebase_local: fn(operation, operation) -> Result(operation, error),
  advance_remote: fn(operation, operation) -> Result(operation, error),
) -> Result(#(Pending(operation), operation), error) {
  case pending {
    Idle -> Ok(#(Idle, remote))
    InFlight(operation) -> {
      use rebased <- result.try(rebase_local(operation, remote))
      use advanced <- result.try(advance_remote(remote, operation))
      Ok(#(InFlight(rebased), advanced))
    }
    InFlightAndBuffered(operation, buffered) -> {
      use rebased_operation <- result.try(rebase_local(operation, remote))
      use after_operation <- result.try(advance_remote(remote, operation))
      use rebased_buffer <- result.try(rebase_local(buffered, after_operation))
      use advanced <- result.try(advance_remote(after_operation, buffered))
      Ok(#(InFlightAndBuffered(rebased_operation, rebased_buffer), advanced))
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Concurrency-log GC
// ─────────────────────────────────────────────────────────────────────────────

/// Drop the log entries that no future window can contain. The
/// `reference_sequence_number` of an operation is the minimum sequence number
/// (MSN) or more, so an entry at the MSN or below it is dead.
pub fn gc_log(
  log: List(LogEntry(operation)),
  minimum_sequence_number: Int,
) -> List(LogEntry(operation)) {
  list.filter(log, fn(e) { e.sequence_number > minimum_sequence_number })
}

// ─────────────────────────────────────────────────────────────────────────────
// Single-inflight / buffer promotion
// ─────────────────────────────────────────────────────────────────────────────

/// Retire the operation that the server acknowledged. A buffered edit becomes
/// the next operation on the wire, and the function builds its wire envelope.
/// The reference sequence of that envelope is the `sequence_number` of the
/// acknowledgement, because the buffer is written against `sequenced` with the
/// acknowledged operation applied.
///
/// The second element of the result is `None` when there was no buffered edit.
/// This is a plain function over a `Pending` value and a wire constructor, and
/// not over kernel state, so every kernel can share it whatever the shape of
/// its state record is.
pub fn promote_buffer(
  pending: Pending(operation),
  sequence_number: Int,
  make_wire: fn(Int, operation) -> wire,
) -> #(Pending(operation), Option(wire)) {
  case pending {
    Idle -> #(Idle, None)
    InFlight(_) -> #(Idle, None)
    InFlightAndBuffered(_, buffered) -> #(
      InFlight(buffered),
      Some(make_wire(sequence_number, buffered)),
    )
  }
}

/// Take the value from a pending `Option` slot, for example the `outbound`
/// field of a kernel. The function returns the value, if there is one, and the
/// empty slot. A second call has no more effect.
pub fn take_pending(pending: Option(a)) -> #(Option(a), Option(a)) {
  case pending {
    None -> #(None, None)
    Some(value) -> #(None, Some(value))
  }
}
