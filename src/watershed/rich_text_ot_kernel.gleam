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

import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import watershed/ot_client
import watershed/rich_text_ot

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
    RichTextOtState(..state, sequenced: sequenced, log: log, pending: pending)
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
        sequenced: sequenced,
        log: log,
        pending: pending,
        outbound: outbound,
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
  #(RichTextOtState(..state, outbound: outbound), taken)
}
