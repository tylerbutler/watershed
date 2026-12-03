import gleam/json
import gleam/option.{None, Some}
import lattice_core/replica_id
import lattice_text/text.{type Text}
import test_support/expect
import watershed/channel
import watershed/counter_kernel
import watershed/text_crdt_kernel
import watershed/tree/checked_test as checked

fn new_a() -> text_crdt_kernel.TextCrdtState {
  text_crdt_kernel.new(replica_id.new("a"))
}

fn must_insert(
  state: text_crdt_kernel.TextCrdtState,
  index: Int,
  value: String,
) -> #(text_crdt_kernel.TextCrdtState, text_crdt_kernel.TextCrdtOperation, Int) {
  let assert Ok(#(
    state,
    _events,
    Some(text_crdt_kernel.Submission(operation, message_id)),
  )) = text_crdt_kernel.insert(state, index, value)
  #(state, operation, message_id)
}

fn must_delete_range(
  state: text_crdt_kernel.TextCrdtState,
  start: Int,
  end: Int,
) -> #(text_crdt_kernel.TextCrdtState, text_crdt_kernel.TextCrdtOperation, Int) {
  let assert Ok(#(
    state,
    _events,
    Some(text_crdt_kernel.Submission(operation, message_id)),
  )) = text_crdt_kernel.delete_range(state, start, end)
  #(state, operation, message_id)
}

fn must_replace_range(
  state: text_crdt_kernel.TextCrdtState,
  start: Int,
  end: Int,
  value: String,
) -> #(text_crdt_kernel.TextCrdtState, text_crdt_kernel.TextCrdtOperation, Int) {
  let assert Ok(#(
    state,
    _events,
    Some(text_crdt_kernel.Submission(operation, message_id)),
  )) = text_crdt_kernel.replace_range(state, start, end, value)
  #(state, operation, message_id)
}

fn must_append(
  state: text_crdt_kernel.TextCrdtState,
  value: String,
) -> #(text_crdt_kernel.TextCrdtState, text_crdt_kernel.TextCrdtOperation, Int) {
  let assert #(
    state,
    _events,
    Some(text_crdt_kernel.Submission(operation, message_id)),
  ) = text_crdt_kernel.append(state, value)
  #(state, operation, message_id)
}

/// A CRDT delta that never legitimately matches a real operation's delta: an
/// empty text authored by a replica no honest client would use. Standing in for
/// a tampered/corrupted server echo, mirroring `same_sequence_crdt_delta`'s use of
/// `sequence.new(replica_id.new("attacker"))` in the sequence channel tests.
fn tampered_delta() -> Text {
  text_crdt_kernel.new(replica_id.new("attacker")).sequenced
}

fn no_operation_meta() -> channel.SequencedMeta {
  channel.SequencedMeta(
    sequence_number: 1,
    last_seen_sequence_number: 0,
    minimum_sequence_number: 0,
    author: 1,
    self: 1,
    quorum: [1],
    roster: [1],
    reference_sequence_number: 0,
    container_index_in_batch: 0,
    transport_author: None,
  )
}

pub fn text_channel_construction_reports_text_type_test() -> Nil {
  let state = channel.new(channel.InitTextCrdt, replica: "a")
  channel.channel_type(state) |> expect.to_equal(channel.TextCrdtChannel)
  channel.init_type(channel.InitTextCrdt)
  |> expect.to_equal(channel.TextCrdtChannel)
  channel.type_to_string(channel.TextCrdtChannel) |> expect.to_equal("textCrdt")
  channel.string_to_type("textCrdt")
  |> expect.to_equal(Ok(channel.TextCrdtChannel))

  let assert channel.TextCrdtState(kernel) = state
  text_crdt_kernel.value(kernel) |> expect.to_equal("")
}

pub fn text_summary_round_trips_test() -> Nil {
  let #(state, operation, _) = must_insert(new_a(), 0, "hi 👋")
  let assert Ok(state) = text_crdt_kernel.ack_local(state, operation)
  let summary = channel.TextCrdtSummary(state.sequenced)
  channel.snapshot_type(summary) |> expect.to_equal(channel.TextCrdtChannel)

  let encoded = checked.value(channel.encode_snapshot(summary))
  let assert Ok(decoded) =
    json.parse(
      json.to_string(encoded),
      checked.value(channel.snapshot_decoder(channel.TextCrdtChannel)),
    )

  channel.same_snapshot(summary, decoded) |> expect.to_be_true()
}

pub fn text_from_snapshot_rebrands_to_the_loading_replica_test() -> Nil {
  let #(state, operation, _) = must_insert(new_a(), 0, "seed")
  let assert Ok(state) = text_crdt_kernel.ack_local(state, operation)
  let summary = channel.TextCrdtSummary(state.sequenced)

  let assert Ok(loaded) = channel.from_snapshot(summary, replica: "b")
  let assert channel.TextCrdtState(kernel) = loaded
  kernel.replica_id |> expect.to_equal(replica_id.new("b"))
  text_crdt_kernel.value(kernel) |> expect.to_equal("seed")
  text_crdt_kernel.sequenced_value(kernel) |> expect.to_equal("seed")
}

pub fn detached_text_attach_carries_optimistic_state_and_promotes_test() -> Nil {
  let assert channel.TextCrdtState(kernel) =
    channel.new(channel.InitTextCrdt, replica: "a")
  let assert Ok(#(kernel, _, Some(_))) =
    text_crdt_kernel.insert(kernel, 0, "draft")
  let detached = channel.TextCrdtState(kernel)

  // Attach snapshot carries the optimistic (pending-inclusive) text, unlike
  // `snapshot`, which would only carry the empty sequenced state.
  let assert channel.TextCrdtSummary(sequenced) =
    checked.value(channel.snapshot(detached))
  text_crdt_kernel.from_sequenced(sequenced, replica_id.new("a"))
  |> text_crdt_kernel.value
  |> expect.to_equal("")

  let assert channel.TextCrdtSummary(optimistic) =
    checked.value(channel.attach_snapshot(detached))
  text_crdt_kernel.from_sequenced(optimistic, replica_id.new("a"))
  |> text_crdt_kernel.value
  |> expect.to_equal("draft")

  let assert Ok(promoted) = channel.attach_state(detached, replica: "a")
  let assert channel.TextCrdtState(promoted_kernel) = promoted
  text_crdt_kernel.value(promoted_kernel) |> expect.to_equal("draft")
  text_crdt_kernel.sequenced_value(promoted_kernel) |> expect.to_equal("draft")
  promoted_kernel.pending |> expect.to_equal([])
}

pub fn text_apply_remote_emits_changed_event_test() -> Nil {
  let local = channel.new(channel.InitTextCrdt, replica: "a")
  let #(_, remote_operation, _) = must_insert(new_a(), 0, "hi")

  let assert Ok(#(channel.TextCrdtState(kernel), events, owed)) =
    channel.apply_remote(
      local,
      channel.TextCrdtOperation(remote_operation),
      no_operation_meta(),
    )
  owed |> expect.to_equal([])
  events
  |> expect.to_equal([
    channel.TextCrdtEvent(text_crdt_kernel.TextCrdtChanged("hi")),
  ])
  text_crdt_kernel.value(kernel) |> expect.to_equal("hi")
}

pub fn text_apply_remote_wrong_operation_type_is_wrong_channel_type_test() -> Nil {
  let state = channel.new(channel.InitTextCrdt, replica: "a")
  channel.apply_remote(
    state,
    channel.CounterOperation(counter_kernel.Increment(1)),
    no_operation_meta(),
  )
  |> expect.to_equal(
    Error(channel.WrongChannelType(
      "remote op does not match the textCrdt channel it was routed to",
    )),
  )
}

pub fn text_ack_local_commits_pending_to_sequenced_test() -> Nil {
  let assert channel.TextCrdtState(kernel) =
    channel.new(channel.InitTextCrdt, replica: "a")
  let assert Ok(#(
    kernel,
    _,
    Some(text_crdt_kernel.Submission(operation, message_id)),
  )) = text_crdt_kernel.insert(kernel, 0, "a")
  let detached = channel.TextCrdtState(kernel)

  let assert Ok(#(channel.TextCrdtState(acked), events, resolution)) =
    channel.ack_local(
      detached,
      channel.TextCrdtOperation(operation),
      channel.TextCrdtMeta(message_id),
      no_operation_meta(),
    )
  events |> expect.to_equal([])
  resolution |> expect.to_equal(None)
  text_crdt_kernel.sequenced_value(acked) |> expect.to_equal("a")
  acked.pending |> expect.to_equal([])
}

pub fn text_ack_local_rejects_mismatched_local_meta_test() -> Nil {
  let assert channel.TextCrdtState(kernel) =
    channel.new(channel.InitTextCrdt, replica: "a")
  let assert Ok(#(kernel, _, Some(text_crdt_kernel.Submission(operation, _)))) =
    text_crdt_kernel.insert(kernel, 0, "a")
  let detached = channel.TextCrdtState(kernel)

  channel.ack_local(
    detached,
    channel.TextCrdtOperation(operation),
    channel.NoMeta,
    no_operation_meta(),
  )
  |> expect.to_equal(
    Error(channel.UnexpectedAck("text CRDT ack is missing its local message id")),
  )
}

pub fn text_ack_local_wrong_message_id_is_unexpected_ack_test() -> Nil {
  let assert channel.TextCrdtState(kernel) =
    channel.new(channel.InitTextCrdt, replica: "a")
  let assert Ok(#(
    kernel,
    _,
    Some(text_crdt_kernel.Submission(operation, message_id)),
  )) = text_crdt_kernel.insert(kernel, 0, "a")
  let detached = channel.TextCrdtState(kernel)

  channel.ack_local(
    detached,
    channel.TextCrdtOperation(operation),
    channel.TextCrdtMeta(message_id + 1),
    no_operation_meta(),
  )
  |> expect.to_equal(
    Error(channel.UnexpectedAck("expected pending message " <> "0")),
  )
}

pub fn other_channel_ack_rejects_text_meta_test() -> Nil {
  let assert channel.CounterState(kernel) =
    channel.new(channel.InitCounter, replica: "a")
  let #(kernel, _, operation, _) = counter_kernel.increment(kernel, 3)
  let detached = channel.CounterState(kernel)

  channel.ack_local(
    detached,
    channel.CounterOperation(operation),
    channel.TextCrdtMeta(0),
    no_operation_meta(),
  )
  |> expect.to_equal(
    Error(channel.UnexpectedAck("counter ack has text CRDT metadata")),
  )
}

pub fn text_same_shape_matches_identical_insert_test() -> Nil {
  let #(_, operation, _) = must_insert(new_a(), 0, "Ada")

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(operation),
  )
  |> expect.to_be_true()
}

pub fn text_same_shape_rejects_changed_insert_diagnostic_test() -> Nil {
  let #(_, operation, _) = must_insert(new_a(), 0, "Ada")
  let assert text_crdt_kernel.Insert(_, _, delta) = operation
  let altered = text_crdt_kernel.Insert(1, "Eve", delta)

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(altered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_rejects_tampered_insert_delta_test() -> Nil {
  let #(_, operation, _) = must_insert(new_a(), 0, "Ada")
  let assert text_crdt_kernel.Insert(index, value, _) = operation
  let tampered = text_crdt_kernel.Insert(index, value, tampered_delta())

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(tampered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_matches_identical_delete_range_test() -> Nil {
  let #(state, _, _) = must_insert(new_a(), 0, "hello")
  let #(_, operation, _) = must_delete_range(state, 1, 3)

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(operation),
  )
  |> expect.to_be_true()
}

pub fn text_same_shape_rejects_changed_delete_range_diagnostic_test() -> Nil {
  let #(state, _, _) = must_insert(new_a(), 0, "hello")
  let #(_, operation, _) = must_delete_range(state, 1, 3)
  let assert text_crdt_kernel.DeleteRange(_, _, delta) = operation
  let altered = text_crdt_kernel.DeleteRange(0, 2, delta)

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(altered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_rejects_tampered_delete_range_delta_test() -> Nil {
  let #(state, _, _) = must_insert(new_a(), 0, "hello")
  let #(_, operation, _) = must_delete_range(state, 1, 3)
  let assert text_crdt_kernel.DeleteRange(start, end, _) = operation
  let tampered = text_crdt_kernel.DeleteRange(start, end, tampered_delta())

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(tampered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_matches_identical_replace_range_test() -> Nil {
  let #(state, _, _) = must_insert(new_a(), 0, "hello")
  let #(_, operation, _) = must_replace_range(state, 0, 1, "H")

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(operation),
  )
  |> expect.to_be_true()
}

pub fn text_same_shape_rejects_changed_replace_range_diagnostic_test() -> Nil {
  let #(state, _, _) = must_insert(new_a(), 0, "hello")
  let #(_, operation, _) = must_replace_range(state, 0, 1, "H")
  let assert text_crdt_kernel.ReplaceRange(_, _, _, delta) = operation
  let altered = text_crdt_kernel.ReplaceRange(0, 1, "J", delta)

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(altered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_rejects_tampered_replace_range_delta_test() -> Nil {
  let #(state, _, _) = must_insert(new_a(), 0, "hello")
  let #(_, operation, _) = must_replace_range(state, 0, 1, "H")
  let assert text_crdt_kernel.ReplaceRange(start, end, value, _) = operation
  let tampered =
    text_crdt_kernel.ReplaceRange(start, end, value, tampered_delta())

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(tampered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_matches_identical_append_test() -> Nil {
  let #(_, operation, _) = must_append(new_a(), "tail")

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(operation),
  )
  |> expect.to_be_true()
}

pub fn text_same_shape_rejects_changed_append_diagnostic_test() -> Nil {
  let #(_, operation, _) = must_append(new_a(), "tail")
  let assert text_crdt_kernel.Append(_, delta) = operation
  let altered = text_crdt_kernel.Append("other", delta)

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(altered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_rejects_tampered_append_delta_test() -> Nil {
  let #(_, operation, _) = must_append(new_a(), "tail")
  let assert text_crdt_kernel.Append(value, _) = operation
  let tampered = text_crdt_kernel.Append(value, tampered_delta())

  channel.same_shape(
    channel.TextCrdtOperation(operation),
    channel.TextCrdtOperation(tampered),
  )
  |> expect.to_be_false()
}

pub fn text_same_shape_rejects_cross_constructor_comparisons_test() -> Nil {
  let #(state, insert_operation, _) = must_insert(new_a(), 0, "hello")
  let #(state, delete_operation, _) = must_delete_range(state, 0, 1)
  let #(state, replace_operation, _) = must_replace_range(state, 0, 1, "H")
  let #(_, append_operation, _) = must_append(state, "!")

  channel.same_shape(
    channel.TextCrdtOperation(insert_operation),
    channel.TextCrdtOperation(delete_operation),
  )
  |> expect.to_be_false()
  channel.same_shape(
    channel.TextCrdtOperation(delete_operation),
    channel.TextCrdtOperation(replace_operation),
  )
  |> expect.to_be_false()
  channel.same_shape(
    channel.TextCrdtOperation(replace_operation),
    channel.TextCrdtOperation(append_operation),
  )
  |> expect.to_be_false()
  channel.same_shape(
    channel.TextCrdtOperation(append_operation),
    channel.TextCrdtOperation(insert_operation),
  )
  |> expect.to_be_false()
}

pub fn text_same_snapshot_compares_canonical_encoding_test() -> Nil {
  let #(state, operation, _) = must_insert(new_a(), 0, "same")
  let assert Ok(state) = text_crdt_kernel.ack_local(state, operation)
  let ours = channel.TextCrdtSummary(state.sequenced)
  let echoed = channel.TextCrdtSummary(state.sequenced)

  channel.same_snapshot(ours, echoed) |> expect.to_be_true()
}

pub fn text_discovers_no_nested_handles_test() -> Nil {
  // Insert text that looks like a serialized handle payload; text never
  // parses its content for nested handles, so this must still return [].
  let handle_shaped_string = "{\"handle\":\"child\"}"
  let #(state, _, _) = must_insert(new_a(), 0, handle_shaped_string)
  channel.handle_addresses(channel.TextCrdtState(state)) |> expect.to_equal([])
}

pub fn text_kernel_rollback_is_reachable_from_channel_operations_test() -> Nil {
  let #(state, first, _) = must_insert(new_a(), 0, "a")
  let #(state, second, second_id) = must_insert(state, 1, "b")

  let assert Ok(#(state, events)) =
    text_crdt_kernel.rollback(state, second, second_id)
  text_crdt_kernel.value(state) |> expect.to_equal("a")
  events |> expect.to_equal([text_crdt_kernel.TextCrdtChanged("a")])

  channel.same_shape(
    channel.TextCrdtOperation(first),
    channel.TextCrdtOperation(first),
  )
  |> expect.to_be_true()
}

pub fn text_kernel_stash_replay_reproduces_channel_operation_test() -> Nil {
  let #(_, stashed_operation, _) = must_insert(new_a(), 0, "resumed")

  let #(state, events, replayed_operation, message_id) =
    text_crdt_kernel.apply_stashed_operation(new_a(), stashed_operation)

  text_crdt_kernel.value(state) |> expect.to_equal("resumed")
  events |> expect.to_equal([text_crdt_kernel.TextCrdtChanged("resumed")])
  channel.same_shape(
    channel.TextCrdtOperation(replayed_operation),
    channel.TextCrdtOperation(stashed_operation),
  )
  |> expect.to_be_true()

  let assert Ok(acked) =
    text_crdt_kernel.ack_local_with_message_id(
      state,
      replayed_operation,
      message_id,
    )
  text_crdt_kernel.sequenced_value(acked) |> expect.to_equal("resumed")
}

pub fn text_kernel_cache_coherence_holds_after_remote_and_local_edits_test() -> Nil {
  let #(state_a, local_operation, _) = must_insert(new_a(), 0, "a")
  let #(_, remote_operation, _) = must_insert(new_a(), 0, "b")
  let #(state_a, _) = text_crdt_kernel.apply_remote(state_a, remote_operation)

  text_crdt_kernel.check_cache_coherence(state_a) |> expect.to_equal(Ok(Nil))

  let assert Ok(state_a) = text_crdt_kernel.ack_local(state_a, local_operation)
  text_crdt_kernel.check_cache_coherence(state_a) |> expect.to_equal(Ok(Nil))
}
