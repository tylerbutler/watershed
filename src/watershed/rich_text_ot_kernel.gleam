//// Stateful client-transform kernel over the checked rich-text Delta algebra.
////
//// The central sequencer broadcasts the operations without a change. This
//// kernel keeps one local operation in flight at most, and it composes the
//// later edits into one buffer. The kernel can thus transform every received
//// operation through a complete concurrency window.
////
//// The transform side comes from the sequence order, and not from an
//// identity. rich-text reverses the side convention of json0, so the
//// operation with the larger sequence number is `Left`, and the other
//// operation is `Right`. An insert of the operation that sequenced first thus
//// comes first. A pending local operation always sequences after every
//// operation that the kernel processes now, so it is always `Left`. The
//// module doc of `ot_client` describes why an identity does not work here.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import watershed/ot_client
import watershed/rich_text_ot
import watershed/rich_text_ot/operation_iterator

type HistorySegment {
  KnownContent(operation_iterator.Operation)
  UnknownContent(Int)
}

pub type RichTextOtState {
  RichTextOtState(
    /// The server-confirmed document.
    sequenced: rich_text_ot.Document,
    /// The sequenced operations that a concurrency window can still contain.
    log: List(ot_client.LogEntry(rich_text_ot.Delta)),
    /// The unacknowledged local edits. The type holds the one operation on the
    /// wire, and the composed buffer of the later edits behind it.
    pending: ot_client.Pending(rich_text_ot.Delta),
    /// An operation that an acknowledgement released onto the wire, which waits
    /// to be sent. `take_outbound` removes it.
    outbound: Option(RichTextOtWireOperation),
    window_floor: Int,
    head_sequence_number: Int,
  )
}

pub type RichTextOtWireOperation {
  RichTextOtWireOperation(
    reference_sequence_number: Int,
    delta: rich_text_ot.Delta,
  )
}

pub type RichTextOtEvent {
  RichTextOtChanged(delta: rich_text_ot.Delta, local: Bool)
}

pub type KernelError {
  UnexpectedAck(detail: String)
  RichTextOtFailure(error: rich_text_ot.Error)
  UnsupportedWindow(detail: String)
}

/// Start with an empty rich-text document.
pub fn new() -> RichTextOtState {
  from_document(rich_text_ot.empty_document())
}

/// Start from a confirmed initial document.
pub fn from_document(document: rich_text_ot.Document) -> RichTextOtState {
  RichTextOtState(
    sequenced: document,
    log: [],
    pending: ot_client.Idle,
    outbound: None,
    window_floor: 0,
    head_sequence_number: 0,
  )
}

/// Restore a sequenced-only summary.
pub fn from_summary(document: rich_text_ot.Document) -> RichTextOtState {
  from_document(document)
}

/// A summary never includes optimistic local edits.
pub fn summary(state: RichTextOtState) -> rich_text_ot.Document {
  state.sequenced
}

pub fn snapshot(
  state: RichTextOtState,
) -> ot_client.Window(rich_text_ot.Document, rich_text_ot.Delta) {
  ot_client.Window(
    state.sequenced,
    state.window_floor,
    state.head_sequence_number,
    state.log,
  )
}

pub fn from_window(
  window: ot_client.Window(rich_text_ot.Document, rich_text_ot.Delta),
) -> Result(RichTextOtState, KernelError) {
  use _ <- result.try(
    ot_client.validate_window(window) |> result.map_error(UnsupportedWindow),
  )
  use _ <- result.try(
    list.try_map(window.history, fn(entry) {
      rich_text_ot.delta_operations(entry.operation)
      |> result.map_error(RichTextOtFailure)
    }),
  )
  use _ <- result.try(
    list.try_fold(
      list.reverse(window.history),
      list.map(
        rich_text_ot.document_to_operations(window.document),
        KnownContent,
      ),
      fn(content, entry) { reverse_history_content(content, entry.operation) },
    ),
  )
  Ok(
    RichTextOtState(
      ..from_document(window.document),
      log: window.history,
      window_floor: window.window_floor,
      head_sequence_number: window.head_sequence_number,
    ),
  )
}

fn reverse_history_content(
  content: List(HistorySegment),
  delta: rich_text_ot.Delta,
) -> Result(List(HistorySegment), KernelError) {
  use #(remaining, before) <- result.try(
    list.try_fold(
      rich_text_ot.delta_to_operations(delta),
      #(content, []),
      fn(acc, operation) {
        let #(remaining, before) = acc
        case operation {
          operation_iterator.Delete(amount) ->
            // Deleted content has no preimage in a Quill delta.
            Ok(#(remaining, [UnknownContent(amount), ..before]))
          operation_iterator.Retain(amount, _) -> {
            use #(parts, remaining) <- result.try(take_history_content(
              remaining,
              amount,
            ))
            Ok(#(remaining, list.append(list.reverse(parts), before)))
          }
          operation_iterator.InsertText(_, _)
          | operation_iterator.InsertEmbed(_, _) -> {
            use #(parts, remaining) <- result.try(take_history_content(
              remaining,
              operation_iterator.length(operation),
            ))
            use _ <- result.try(
              list.try_fold(
                parts,
                operation_iterator.new([operation]),
                fn(iterator, part) {
                  use #(expected, iterator) <- result.try(
                    operation_iterator.take(
                      iterator,
                      history_content_length(part),
                    )
                    |> result.map_error(history_boundary_error),
                  )
                  case part {
                    UnknownContent(_) -> Ok(iterator)
                    KnownContent(actual) -> {
                      let matches = case actual, expected {
                        operation_iterator.InsertText(actual, _),
                          operation_iterator.InsertText(expected, _)
                        -> actual == expected
                        operation_iterator.InsertEmbed(actual, _),
                          operation_iterator.InsertEmbed(expected, _)
                        -> actual == expected
                        _, _ -> False
                      }
                      case matches {
                        True -> Ok(iterator)
                        False ->
                          Error(UnsupportedWindow(
                            "rich-text history insertion does not match the document",
                          ))
                      }
                    }
                  }
                },
              ),
            )
            Ok(#(remaining, before))
          }
        }
      },
    ),
  )
  Ok(list.append(list.reverse(before), remaining))
}

fn history_content_length(content: HistorySegment) -> Int {
  case content {
    KnownContent(operation) -> operation_iterator.length(operation)
    UnknownContent(amount) -> amount
  }
}

fn take_history_content(
  content: List(HistorySegment),
  amount: Int,
) -> Result(#(List(HistorySegment), List(HistorySegment)), KernelError) {
  case amount, content {
    0, _ -> Ok(#([], content))
    _, [] ->
      Error(UnsupportedWindow("rich-text history exceeds its apply context"))
    _, [first, ..rest] -> {
      let length = history_content_length(first)
      let taken = int.min(length, amount)
      use #(part, remainder) <- result.try(split_history_content(first, taken))
      let rest = case remainder {
        None -> rest
        Some(remainder) -> [remainder, ..rest]
      }
      use #(parts, rest) <- result.try(take_history_content(
        rest,
        amount - taken,
      ))
      Ok(#([part, ..parts], rest))
    }
  }
}

fn split_history_content(
  content: HistorySegment,
  amount: Int,
) -> Result(#(HistorySegment, Option(HistorySegment)), KernelError) {
  let remaining = history_content_length(content) - amount
  case content {
    UnknownContent(_) ->
      Ok(
        #(UnknownContent(amount), case remaining {
          0 -> None
          _ -> Some(UnknownContent(remaining))
        }),
      )
    KnownContent(operation) -> {
      use #(part, iterator) <- result.try(
        operation_iterator.take(operation_iterator.new([operation]), amount)
        |> result.map_error(history_boundary_error),
      )
      use remainder <- result.try(case remaining {
        0 -> Ok(None)
        _ ->
          operation_iterator.take(iterator, remaining)
          |> result.map(fn(pair) { Some(KnownContent(pair.0)) })
          |> result.map_error(history_boundary_error)
      })
      Ok(#(KnownContent(part), remainder))
    }
  }
}

fn history_boundary_error(
  error: operation_iterator.IteratorError,
) -> KernelError {
  case error {
    operation_iterator.SplitBoundary(offset) ->
      RichTextOtFailure(rich_text_ot.InvalidBoundary(offset))
  }
}

pub fn pending_wire(
  state: RichTextOtState,
  reference: Int,
) -> Option(RichTextOtWireOperation) {
  ot_client.in_flight(state.pending)
  |> result.map(RichTextOtWireOperation(reference, _))
  |> option.from_result
}

/// The optimistic document. This is the confirmed state with the pending
/// local edits after it.
pub fn view(
  state: RichTextOtState,
) -> Result(rich_text_ot.Document, KernelError) {
  case state.pending {
    ot_client.Idle -> Ok(state.sequenced)
    ot_client.InFlight(delta) -> apply_operation(state.sequenced, delta)
    ot_client.InFlightAndBuffered(delta, buffered) -> {
      use after_delta <- result.try(apply_operation(state.sequenced, delta))
      apply_operation(after_delta, buffered)
    }
  }
}

pub fn apply_operation(
  document: rich_text_ot.Document,
  delta: rich_text_ot.Delta,
) -> Result(rich_text_ot.Document, KernelError) {
  rich_text_ot.apply(document, delta) |> result.map_error(RichTextOtFailure)
}

pub fn transform(
  a: rich_text_ot.Delta,
  b: rich_text_ot.Delta,
  side: rich_text_ot.Side,
) -> Result(rich_text_ot.Delta, KernelError) {
  rich_text_ot.transform(a, b, side) |> result.map_error(RichTextOtFailure)
}

pub fn compose(
  a: rich_text_ot.Delta,
  b: rich_text_ot.Delta,
) -> Result(rich_text_ot.Delta, KernelError) {
  rich_text_ot.compose(a, b) |> result.map_error(RichTextOtFailure)
}

pub fn invert(
  delta: rich_text_ot.Delta,
  base: rich_text_ot.Document,
) -> Result(rich_text_ot.Delta, KernelError) {
  rich_text_ot.invert(delta, base) |> result.map_error(RichTextOtFailure)
}

/// Apply a local edit optimistically. The kernel releases only the first
/// pending edit to the caller. It composes each later edit into the one
/// buffer.
pub fn submit(
  state: RichTextOtState,
  delta: rich_text_ot.Delta,
  reference_sequence_number: Int,
) -> Result(
  #(RichTextOtState, Option(RichTextOtWireOperation), List(RichTextOtEvent)),
  KernelError,
) {
  use delta <- result.try(
    rich_text_ot.delta_operations(delta)
    |> result.map_error(RichTextOtFailure),
  )
  use current <- result.try(view(state))
  use _ <- result.try(apply_operation(current, delta))
  let events = [RichTextOtChanged(delta, True)]
  use #(pending, to_send) <- result.try(ot_client.hold_local(
    state.pending,
    delta,
    compose,
  ))
  Ok(#(
    RichTextOtState(..state, pending: pending),
    option.map(to_send, RichTextOtWireOperation(reference_sequence_number, _)),
    events,
  ))
}

/// Integrate a sequenced operation from another author. The kernel advances
/// the emitted delta through every pending local layer. That delta is thus the
/// exact change to the optimistic editor view, and not only the change to the
/// confirmed document.
pub fn apply_remote(
  state: RichTextOtState,
  wire: RichTextOtWireOperation,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(#(RichTextOtState, List(RichTextOtEvent)), KernelError) {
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
  use head_delta <- result.try(
    ot_client.to_head_context(
      state.log,
      wire.reference_sequence_number,
      sequence_number,
      wire.delta,
      fn(current, entry) {
        transform(current, entry.operation, rich_text_ot.Left)
      },
    ),
  )
  use sequenced <- result.try(apply_operation(state.sequenced, head_delta))
  use #(pending, remote_after_pending) <- result.try(
    ot_client.rebase_pending(
      state.pending,
      head_delta,
      fn(local, remote) { transform(local, remote, rich_text_ot.Left) },
      fn(remote, local) { transform(remote, local, rich_text_ot.Right) },
    ),
  )
  let log =
    ot_client.gc_log(
      list.append(state.log, [ot_client.LogEntry(sequence_number, head_delta)]),
      minimum_sequence_number,
    )
  let state =
    RichTextOtState(
      ..state,
      sequenced: sequenced,
      log: log,
      pending: pending,
      window_floor: int_max(state.window_floor, minimum_sequence_number),
      head_sequence_number: sequence_number,
    )
  Ok(#(state, [RichTextOtChanged(remote_after_pending, False)]))
}

/// Commit the operation on the wire, which the kernel can have rebased. The
/// function ignores the echoed body on purpose, because the FIFO order of the
/// acknowledgement identifies the operation.
pub fn ack_local(
  state: RichTextOtState,
  _echoed_wire: RichTextOtWireOperation,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(#(RichTextOtState, List(RichTextOtEvent)), KernelError) {
  use in_flight <- result.try(
    ot_client.in_flight(state.pending)
    |> result.replace_error(UnexpectedAck("ack with nothing in flight")),
  )
  use sequenced <- result.try(apply_operation(state.sequenced, in_flight))
  let log =
    ot_client.gc_log(
      list.append(state.log, [ot_client.LogEntry(sequence_number, in_flight)]),
      minimum_sequence_number,
    )
  let #(pending, outbound) =
    ot_client.promote_buffer(
      state.pending,
      sequence_number,
      RichTextOtWireOperation,
    )
  Ok(
    #(
      RichTextOtState(
        ..state,
        sequenced: sequenced,
        log: log,
        pending: pending,
        outbound: outbound,
        window_floor: int_max(state.window_floor, minimum_sequence_number),
        head_sequence_number: sequence_number,
      ),
      [],
    ),
  )
}

/// Take the operation that an acknowledgement released. After that, each
/// further call gives `None`.
pub fn take_outbound(
  state: RichTextOtState,
) -> #(RichTextOtState, Option(RichTextOtWireOperation)) {
  let #(outbound, taken) = ot_client.take_pending(state.outbound)
  #(
    RichTextOtState(..state, outbound: outbound),
    option.then(taken, fn(_) { pending_wire(state, state.head_sequence_number) }),
  )
}

fn int_max(a: Int, b: Int) -> Int {
  case a > b {
    True -> a
    False -> b
  }
}
