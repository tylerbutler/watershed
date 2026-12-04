//// FifoWorkQueue ↔ runtime wiring tests: the fifo_work_queue
//// kernel driven through `channel` + `runtime_core` + the wire codecs. Kernel
//// FIFO/job semantics are covered by `fifo_work_queue_kernel_test`/the fuzz
//// model; these pin the *wiring*: operation/snapshot encode-decode,
//// `same_shape`, detached add/acquire carried through attach, and two-client
//// FIFO convergence (add / acquire / complete / release) over sequenced
//// operations.

import watershed/tree/checked_test as checked

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect

import signet/types as token
import spillway/message
import spillway/types

import watershed/channel
import watershed/fifo_work_queue_kernel
import watershed/handle
import watershed/runtime_core.{type Core}
import watershed/wire
import watershed/wire/op as wire_op

const id_a = "default_doc_1"

const id_b = "default_doc_2"

const fifo_work_queue_address = "watershed/oc-1"

// ── fixtures ────────────────────────────────────────────────────────────────

fn json_to_dynamic(value: Json) -> Dynamic {
  case json.parse(json.to_string(value), decode.dynamic) {
    Ok(dynamic_value) -> dynamic_value
    Error(_) -> panic as "fixture JSON failed to re-parse"
  }
}

fn connected_message(client_id: String) -> message.ConnectedMessage(Dynamic) {
  message.ConnectedMessage(
    claims: token.TokenClaims(
      document_id: "doc",
      scopes: [token.DocRead, token.DocWrite],
      tenant_id: "default",
      user: token.User(id: "user", properties: dict.new()),
      issued_at: 0,
      expiration: 0,
      version: "1.0",
      jti: None,
    ),
    client_id: client_id,
    existing: True,
    max_message_size: 16_000,
    mode: types.WriteMode,
    service_configuration: types.ServiceConfiguration(
      block_size: 65_536,
      max_message_size: 16_000,
      noop_time_frequency: None,
      noop_count_frequency: None,
    ),
    initial_clients: [],
    initial_messages: [],
    initial_signals: [],
    supported_versions: ["^0.1.0"],
    supported_features: dict.new(),
    version: "^0.1.0",
    timestamp: None,
    checkpoint_sequence_number: Some(1),
    epoch: None,
    relay_service_agent: None,
    summary_context: None,
  )
}

fn bootstrap(client_id: String) -> Core {
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap(connected_message(client_id), summary: None)
  core
}

fn sequenced_message(
  author: String,
  sequence_number: Int,
  out: wire.OutboundOperation,
) -> types.SequencedDocumentMessage(Dynamic) {
  types.SequencedDocumentMessage(
    client_id: Some(author),
    sequence_number: sequence_number,
    minimum_sequence_number: 0,
    client_sequence_number: out.client_sequence_number,
    reference_sequence_number: out.reference_sequence_number,
    message_type: out.operation_type,
    contents: json_to_dynamic(out.contents),
    metadata: None,
    server_metadata: None,
    origin: None,
    traces: None,
    timestamp: 0,
    data: None,
  )
}

fn expect_ok(
  result: Result(
    #(Core, List(#(String, channel.ChannelEvent)), List(wire.OutboundOperation)),
    runtime_core.CoreError,
  ),
) -> #(Core, List(wire.OutboundOperation)) {
  case result {
    Ok(#(core, _events, outbound)) -> #(core, outbound)
    Error(error) ->
      panic as { "FIFO work queue command failed: " <> string.inspect(error) }
  }
}

fn ingest(
  core: Core,
  sequenced: types.SequencedDocumentMessage(Dynamic),
) -> #(Core, runtime_core.Ingested) {
  case runtime_core.handle_sequenced(core, sequenced) {
    Ok(pair) -> pair
    Error(error) ->
      panic as { "handle_sequenced failed: " <> string.inspect(error) }
  }
}

// ── wire codec ────────────────────────────────────────────────────────────────

/// The four queue operations survive the channel operation wire round trip.
pub fn fifo_work_queue_operation_wire_round_trips_test() -> Nil {
  round_trip_operation(fifo_work_queue_kernel.Add(json.string("job")))
  round_trip_operation(fifo_work_queue_kernel.Acquire("acq-7"))
  round_trip_operation(fifo_work_queue_kernel.Complete("acq-7"))
  round_trip_operation(fifo_work_queue_kernel.Release("acq-7"))
}

fn round_trip_operation(
  operation: fifo_work_queue_kernel.FifoWorkQueueOperation,
) -> Nil {
  let encoded =
    checked.value(
      wire_op.encode_channel_operation(channel.FifoWorkQueueOperation(operation)),
    )
  let assert Ok(decoded) =
    json.parse(
      json.to_string(encoded),
      checked.value(wire_op.channel_operation_decoder(
        channel.FifoWorkQueueChannel,
      )),
    )
  json.to_string(checked.value(wire_op.encode_channel_operation(decoded)))
  |> expect.to_equal(json.to_string(encoded))
}

// ── snapshot codec ────────────────────────────────────────────────────────────

/// A summary with a queued value and a held job survives the snapshot codec.
pub fn fifo_work_queue_snapshot_round_trips_test() -> Nil {
  let #(state, _) =
    fifo_work_queue_kernel.add_detached(
      fifo_work_queue_kernel.new(),
      json.string("queued"),
    )
  let #(state, _) =
    fifo_work_queue_kernel.add_detached(state, json.string("held"))
  // Acquire the head into a job so the snapshot carries a jobs entry.
  let #(state, _, _) = fifo_work_queue_kernel.acquire_detached(state, "acq-9")

  let snapshot =
    channel.FifoWorkQueueSnapshot(
      fifo_work_queue_kernel.summary_queue(state),
      fifo_work_queue_kernel.summary_jobs(state),
    )
  let encoded = checked.value(channel.encode_snapshot(snapshot))
  let assert Ok(decoded) =
    json.parse(
      json.to_string(encoded),
      checked.value(channel.snapshot_decoder(channel.FifoWorkQueueChannel)),
    )
  channel.same_snapshot(snapshot, decoded) |> expect.to_be_true()
}

pub fn fifo_work_queue_channel_type_round_trips_test() -> Nil {
  channel.type_to_string(channel.FifoWorkQueueChannel)
  |> channel.string_to_type
  |> expect.to_equal(Ok(channel.FifoWorkQueueChannel))
}

// ── echo / same_shape ─────────────────────────────────────────────────────────

pub fn fifo_work_queue_same_shape_echo_test() -> Nil {
  let add =
    channel.FifoWorkQueueOperation(fifo_work_queue_kernel.Add(json.string("j")))
  channel.same_shape(add, add) |> expect.to_be_true()

  // A different value, id, or operation kind is not the same shape.
  let other =
    channel.FifoWorkQueueOperation(fifo_work_queue_kernel.Add(json.string("k")))
  channel.same_shape(add, other) |> expect.to_be_false()

  let acquire =
    channel.FifoWorkQueueOperation(fifo_work_queue_kernel.Acquire("acq-1"))
  channel.same_shape(acquire, acquire) |> expect.to_be_true()
  channel.same_shape(
    acquire,
    channel.FifoWorkQueueOperation(fifo_work_queue_kernel.Acquire("acq-2")),
  )
  |> expect.to_be_false()
  channel.same_shape(add, acquire) |> expect.to_be_false()
}

// ── detached add carried through attach ───────────────────────────────────────

pub fn detached_add_attaches_with_optimistic_queue_test() -> Nil {
  let core =
    bootstrap(id_a)
    |> runtime_core.create_detached(
      fifo_work_queue_address,
      channel.InitFifoWorkQueue,
    )
    |> expect.to_be_ok

  let #(core, _) =
    expect_ok(runtime_core.fifo_work_queue_add(
      core,
      fifo_work_queue_address,
      json.string("d1"),
    ))
  let #(core, _) =
    expect_ok(runtime_core.fifo_work_queue_add(
      core,
      fifo_work_queue_address,
      json.string("d2"),
    ))
  runtime_core.fifo_work_queue_size(core, fifo_work_queue_address)
  |> expect.to_equal(Ok(2))

  // Attaching the channel preserves the detached items.
  let #(core, _attach_out) =
    expect_ok(runtime_core.set(
      core,
      "watershed/root",
      "q",
      handle.encode_handle(fifo_work_queue_address),
    ))
  runtime_core.fifo_work_queue_size(core, fifo_work_queue_address)
  |> expect.to_equal(Ok(2))
  runtime_core.fifo_work_queue_items(core, fifo_work_queue_address)
  |> list.map(json.to_string)
  |> expect.to_equal([
    json.to_string(json.string("d1")),
    json.to_string(json.string("d2")),
  ])
}

// ── two-client FIFO convergence ───────────────────────────────────────────────

/// Two attached clients converge on add / acquire / release / complete driven
/// entirely through sequenced operations: adds append FIFO, an acquire removes
/// the head into a job on both replicas (delivering the item via the `Acquired`
/// event), a release returns it to the tail, and a complete drops it.
pub fn two_clients_converge_via_sequenced_operations_test() -> Nil {
  let #(core_a, core_b, sequence_number) = attached_pair()

  // A appends job1 then job2; sequence each operation to both replicas.
  let #(core_a, add1) =
    expect_ok(runtime_core.fifo_work_queue_add(
      core_a,
      fifo_work_queue_address,
      json.string("job1"),
    ))
  let assert [add1_operation] = add1
  let #(core_a, core_b, sequence_number, _) =
    drive(core_a, core_b, id_a, sequence_number, add1_operation)

  let #(core_a, add2) =
    expect_ok(runtime_core.fifo_work_queue_add(
      core_a,
      fifo_work_queue_address,
      json.string("job2"),
    ))
  let assert [add2_operation] = add2
  let #(core_a, core_b, sequence_number, _) =
    drive(core_a, core_b, id_a, sequence_number, add2_operation)

  runtime_core.fifo_work_queue_size(core_a, fifo_work_queue_address)
  |> expect.to_equal(Ok(2))
  runtime_core.fifo_work_queue_size(core_b, fifo_work_queue_address)
  |> expect.to_equal(Ok(2))

  // B acquires the head; the operation is non-optimistic, so B's size is
  // unchanged until it sequences.
  let #(core_b, acq) =
    expect_ok(runtime_core.fifo_work_queue_acquire(
      core_b,
      fifo_work_queue_address,
      "acq-1",
    ))
  let assert [acq_operation] = acq
  runtime_core.fifo_work_queue_size(core_b, fifo_work_queue_address)
  |> expect.to_equal(Ok(2))
  // Author = B, so B acks (author-side events) while A applies remotely.
  let #(core_a, core_b, sequence_number, b_events) =
    drive(core_a, core_b, id_b, sequence_number, acq_operation)

  // The head (job1) is delivered to B via the Acquired event.
  let assert Ok(acquired) = acquired_value(b_events)
  acquired |> expect.to_equal(json.to_string(json.string("job1")))
  runtime_core.fifo_work_queue_size(core_a, fifo_work_queue_address)
  |> expect.to_equal(Ok(1))
  runtime_core.fifo_work_queue_size(core_b, fifo_work_queue_address)
  |> expect.to_equal(Ok(1))

  // B releases the job; job1 returns to the tail on both replicas.
  let #(core_b, rel) =
    expect_ok(runtime_core.fifo_work_queue_release(
      core_b,
      fifo_work_queue_address,
      "acq-1",
    ))
  let assert [rel_operation] = rel
  let #(core_a, core_b, sequence_number, _) =
    drive(core_a, core_b, id_b, sequence_number, rel_operation)
  runtime_core.fifo_work_queue_items(core_a, fifo_work_queue_address)
  |> list.map(json.to_string)
  |> expect.to_equal([
    json.to_string(json.string("job2")),
    json.to_string(json.string("job1")),
  ])
  runtime_core.fifo_work_queue_size(core_a, fifo_work_queue_address)
  |> expect.to_equal(Ok(2))

  // A acquires the new head (job2, FIFO), then completes it: it is dropped.
  let #(core_a, acq2) =
    expect_ok(runtime_core.fifo_work_queue_acquire(
      core_a,
      fifo_work_queue_address,
      "acq-2",
    ))
  let assert [acq2_operation] = acq2
  let #(core_a, core_b, sequence_number, a_events) =
    drive(core_a, core_b, id_a, sequence_number, acq2_operation)
  let assert Ok(acquired) = acquired_value(a_events)
  acquired |> expect.to_equal(json.to_string(json.string("job2")))

  let #(core_a, comp) =
    expect_ok(runtime_core.fifo_work_queue_complete(
      core_a,
      fifo_work_queue_address,
      "acq-2",
    ))
  let assert [comp_operation] = comp
  let #(core_a, core_b, _sequence_number, _) =
    drive(core_a, core_b, id_a, sequence_number, comp_operation)

  // job2 completed and dropped; job1 remains queued on both.
  runtime_core.fifo_work_queue_items(core_a, fifo_work_queue_address)
  |> list.map(json.to_string)
  |> expect.to_equal([json.to_string(json.string("job1"))])
  runtime_core.fifo_work_queue_items(core_a, fifo_work_queue_address)
  |> expect.to_equal(runtime_core.fifo_work_queue_items(
    core_b,
    fifo_work_queue_address,
  ))
  runtime_core.fifo_work_queue_jobs(core_a, fifo_work_queue_address)
  |> list.length
  |> expect.to_equal(0)
}

/// A client that acquired a job then leaves the session has its held job
/// re-released to the queue on the remaining replica via a sequenced `"leave"`
/// system message, so another client can re-acquire it.
pub fn acquired_job_re_releases_on_client_leave_test() -> Nil {
  let #(core_a, core_b, sequence_number) = attached_pair()

  // A appends job1.
  let #(core_a, add1) =
    expect_ok(runtime_core.fifo_work_queue_add(
      core_a,
      fifo_work_queue_address,
      json.string("job1"),
    ))
  let assert [add1_operation] = add1
  let #(core_a, core_b, sequence_number, _) =
    drive(core_a, core_b, id_a, sequence_number, add1_operation)

  // B acquires job1; it becomes B's held job on both replicas.
  let #(core_b, acq) =
    expect_ok(runtime_core.fifo_work_queue_acquire(
      core_b,
      fifo_work_queue_address,
      "acq-1",
    ))
  let assert [acq_operation] = acq
  let #(core_a, _core_b, sequence_number, _) =
    drive(core_a, core_b, id_b, sequence_number, acq_operation)
  runtime_core.fifo_work_queue_size(core_a, fifo_work_queue_address)
  |> expect.to_equal(Ok(0))
  runtime_core.fifo_work_queue_jobs(core_a, fifo_work_queue_address)
  |> list.length
  |> expect.to_equal(1)

  // B leaves: the server sequences a "leave" carrying B's id; A re-releases
  // job1 back to the queue, surfacing it as an Added event.
  let #(core_a, ingested) = ingest(core_a, leave_msg(id_b, sequence_number + 1))
  let assert Ok(added) = added_value(ingested.events)
  added |> expect.to_equal(json.to_string(json.string("job1")))
  runtime_core.fifo_work_queue_items(core_a, fifo_work_queue_address)
  |> list.map(json.to_string)
  |> expect.to_equal([json.to_string(json.string("job1"))])
  runtime_core.fifo_work_queue_jobs(core_a, fifo_work_queue_address)
  |> list.length
  |> expect.to_equal(0)

  // A can now re-acquire the freed job.
  let #(core_a, acq2) =
    expect_ok(runtime_core.fifo_work_queue_acquire(
      core_a,
      fifo_work_queue_address,
      "acq-2",
    ))
  let assert [acq2_operation] = acq2
  let #(_core_a, ingested_a) =
    ingest(core_a, sequenced_message(id_a, sequence_number + 2, acq2_operation))
  let assert Ok(acquired) = acquired_value(ingested_a.events)
  acquired |> expect.to_equal(json.to_string(json.string("job1")))
}

pub fn fifo_work_queue_duplicate_acquire_preserves_both_replicas_test() -> Nil {
  let pair = attached_pair()
  let #(core_a, core_b, sequence_number) =
    list.fold(["held", "queued"], pair, fn(pair, value) {
      let #(core_a, core_b, sequence_number) = pair
      let #(core_a, outbound) =
        expect_ok(runtime_core.fifo_work_queue_add(
          core_a,
          fifo_work_queue_address,
          json.string(value),
        ))
      let assert [operation] = outbound
      let #(core_a, core_b, sequence_number, _) =
        drive(core_a, core_b, id_a, sequence_number, operation)
      #(core_a, core_b, sequence_number)
    })
  let #(core_a, outbound) =
    expect_ok(runtime_core.fifo_work_queue_acquire(
      core_a,
      fifo_work_queue_address,
      "same-id",
    ))
  let assert [operation] = outbound
  let #(core_a, core_b, sequence_number, _) =
    drive(core_a, core_b, id_a, sequence_number, operation)
  let held = runtime_core.fifo_work_queue_jobs(core_a, fifo_work_queue_address)

  let #(core_b, outbound) =
    expect_ok(runtime_core.fifo_work_queue_acquire(
      core_b,
      fifo_work_queue_address,
      "same-id",
    ))
  let assert [operation] = outbound
  let sequenced = sequenced_message(id_b, sequence_number + 1, operation)
  let #(core_a, remote) = ingest(core_a, sequenced)
  let #(core_b, local) = ingest(core_b, sequenced)
  remote.events |> expect.to_equal([])
  remote.resolutions |> expect.to_equal([])
  local.events |> expect.to_equal([])
  local.resolutions
  |> expect.to_equal([
    #(
      fifo_work_queue_address,
      channel.AcquireResolved(
        "same-id",
        fifo_work_queue_kernel.AcquireIdInUse("same-id"),
      ),
    ),
  ])
  list.each([core_a, core_b], fn(core) {
    runtime_core.fifo_work_queue_items(core, fifo_work_queue_address)
    |> expect.to_equal([json.string("queued")])
    runtime_core.fifo_work_queue_jobs(core, fifo_work_queue_address)
    |> expect.to_equal(held)
  })

  let #(core_a, outbound) =
    expect_ok(runtime_core.fifo_work_queue_release(
      core_a,
      fifo_work_queue_address,
      "same-id",
    ))
  let assert [operation] = outbound
  let #(core_a, core_b, _, _) =
    drive(core_a, core_b, id_a, sequence_number + 1, operation)
  list.each([core_a, core_b], fn(core) {
    runtime_core.fifo_work_queue_items(core, fifo_work_queue_address)
    |> expect.to_equal([json.string("queued"), json.string("held")])
    runtime_core.fifo_work_queue_jobs(core, fifo_work_queue_address)
    |> expect.to_equal([])
  })
}

pub fn fifo_work_queue_detached_duplicate_resolves_without_events_test() -> Nil {
  let core =
    bootstrap(id_a)
    |> runtime_core.create_detached(
      fifo_work_queue_address,
      channel.InitFifoWorkQueue,
    )
    |> expect.to_be_ok
  let core =
    list.fold(["held", "queued"], core, fn(core, value) {
      let #(core, _) =
        expect_ok(runtime_core.fifo_work_queue_add(
          core,
          fifo_work_queue_address,
          json.string(value),
        ))
      core
    })
  let assert Ok(#(
    core,
    _,
    [],
    Some(fifo_work_queue_kernel.AcquiredItem("same-id", _)),
  )) =
    runtime_core.fifo_work_queue_acquire_submit(
      core,
      fifo_work_queue_address,
      "same-id",
    )
  let held = runtime_core.fifo_work_queue_jobs(core, fifo_work_queue_address)
  let assert Ok(#(core, events, outbound, outcome)) =
    runtime_core.fifo_work_queue_acquire_submit(
      core,
      fifo_work_queue_address,
      "same-id",
    )
  events |> expect.to_equal([])
  outbound |> expect.to_equal([])
  outcome
  |> expect.to_equal(Some(fifo_work_queue_kernel.AcquireIdInUse("same-id")))
  runtime_core.fifo_work_queue_items(core, fifo_work_queue_address)
  |> expect.to_equal([json.string("queued")])
  runtime_core.fifo_work_queue_jobs(core, fifo_work_queue_address)
  |> expect.to_equal(held)
}

pub fn fifo_work_queue_unicode_client_leave_order_test() -> Nil {
  let #(core_a, core_b, sequence_number) =
    list.fold(
      [#("\u{10000}", "supplementary"), #("\u{e000}", "bmp")],
      attached_pair(),
      fn(pair, entry) {
        let #(core_a, core_b, sequence_number) = pair
        let #(acquire_id, value) = entry
        let #(core_a, outbound) =
          expect_ok(runtime_core.fifo_work_queue_add(
            core_a,
            fifo_work_queue_address,
            json.string(value),
          ))
        let assert [operation] = outbound
        let #(core_a, core_b, sequence_number, _) =
          drive(core_a, core_b, id_a, sequence_number, operation)
        let #(core_b, outbound) =
          expect_ok(runtime_core.fifo_work_queue_acquire(
            core_b,
            fifo_work_queue_address,
            acquire_id,
          ))
        let assert [operation] = outbound
        let #(core_a, core_b, sequence_number, _) =
          drive(core_a, core_b, id_b, sequence_number, operation)
        #(core_a, core_b, sequence_number)
      },
    )
  let leaving = leave_msg(id_b, sequence_number + 1)
  let #(core_a, ingested_a) = ingest(core_a, leaving)
  let #(core_b, ingested_b) = ingest(core_b, leaving)
  let expected_events = [
    #(
      fifo_work_queue_address,
      channel.FifoWorkQueueEvent(fifo_work_queue_kernel.Added(
        json.string("bmp"),
        False,
        False,
      )),
    ),
    #(
      fifo_work_queue_address,
      channel.FifoWorkQueueEvent(fifo_work_queue_kernel.Added(
        json.string("supplementary"),
        False,
        False,
      )),
    ),
  ]
  ingested_a.events |> expect.to_equal(expected_events)
  ingested_b.events |> expect.to_equal(expected_events)
  list.each([core_a, core_b], fn(core) {
    runtime_core.fifo_work_queue_items(core, fifo_work_queue_address)
    |> expect.to_equal([json.string("bmp"), json.string("supplementary")])
    runtime_core.fifo_work_queue_jobs(core, fifo_work_queue_address)
    |> expect.to_equal([])
  })
}

/// A membership `"leave"` for a client that holds no jobs (and matches no
/// per-client state) is a harmless no-operation: the queue is untouched.
pub fn leave_for_unrelated_client_is_noop_test() -> Nil {
  let #(core_a, core_b, sequence_number) = attached_pair()

  let #(core_a, add1) =
    expect_ok(runtime_core.fifo_work_queue_add(
      core_a,
      fifo_work_queue_address,
      json.string("job1"),
    ))
  let assert [add1_operation] = add1
  let #(core_a, _core_b, sequence_number, _) =
    drive(core_a, core_b, id_a, sequence_number, add1_operation)

  let #(core_a, ingested) =
    ingest(core_a, leave_msg("phantom_99", sequence_number + 1))
  ingested.events |> expect.to_equal([])
  runtime_core.fifo_work_queue_items(core_a, fifo_work_queue_address)
  |> list.map(json.to_string)
  |> expect.to_equal([json.to_string(json.string("job1"))])
}

/// A sequenced `"leave"` system message in the shape the server actually
/// sends: `clientId` is null, `contents` is null, and `data` carries the
/// departing client's id as JSON *text* (floodgate builds it with
/// `json.string(id) |> json.to_string`), stamped with a sequence number.
fn leave_msg(
  leaving: String,
  sequence_number: Int,
) -> types.SequencedDocumentMessage(Dynamic) {
  types.SequencedDocumentMessage(
    client_id: None,
    sequence_number: sequence_number,
    minimum_sequence_number: 0,
    client_sequence_number: -1,
    reference_sequence_number: sequence_number - 1,
    message_type: "leave",
    contents: json_to_dynamic(json.null()),
    metadata: None,
    server_metadata: None,
    origin: None,
    traces: None,
    timestamp: 0,
    data: Some(json.to_string(json.string(leaving))),
  )
}

fn added_value(
  events: List(#(String, channel.ChannelEvent)),
) -> Result(String, Nil) {
  list.fold(events, Error(Nil), fn(found, tagged) {
    case found, tagged.1 {
      Ok(_), channel.MapEvent(_)
      | Ok(_), channel.CounterEvent(_)
      | Ok(_), channel.PnCounterEvent(_)
      | Ok(_), channel.GCounterEvent(_)
      | Ok(_), channel.LwwRegisterEvent(_)
      | Ok(_), channel.LwwMapEvent(_)
      | Ok(_), channel.MvRegisterEvent(_)
      | Ok(_), channel.OrMapEvent(_)
      | Ok(_), channel.OrSetEvent(_)
      | Ok(_), channel.GSetEvent(_)
      | Ok(_), channel.TwoPSetEvent(_)
      | Ok(_), channel.RegisterMapEvent(_)
      | Ok(_), channel.ClaimsEvent(_)
      | Ok(_), channel.TaskManagerEvent(_)
      | Ok(_), channel.PactMapEvent(_)
      | Ok(_), channel.JsonOtEvent(_)
      | Ok(_), channel.DirectoryEvent(_)
      | Ok(_), channel.FifoWorkQueueEvent(_)
      | Ok(_), channel.SequenceCrdtEvent(_)
      | Ok(_), channel.RichTextOtEvent(_)
      | Ok(_), channel.TextCrdtEvent(_)
      | Ok(_), channel.TreeEvent(_)
      | Ok(_), channel.TreeCommitApplied(_, _, _, _)
      | Ok(_), channel.TreeCommitSettled(_, _)
      -> found
      Error(_),
        channel.FifoWorkQueueEvent(fifo_work_queue_kernel.Added(value, _, _))
      -> Ok(json.to_string(value))
      Error(_), channel.MapEvent(_)
      | Error(_), channel.CounterEvent(_)
      | Error(_), channel.PnCounterEvent(_)
      | Error(_), channel.GCounterEvent(_)
      | Error(_), channel.LwwRegisterEvent(_)
      | Error(_), channel.LwwMapEvent(_)
      | Error(_), channel.MvRegisterEvent(_)
      | Error(_), channel.OrMapEvent(_)
      | Error(_), channel.OrSetEvent(_)
      | Error(_), channel.GSetEvent(_)
      | Error(_), channel.TwoPSetEvent(_)
      | Error(_), channel.RegisterMapEvent(_)
      | Error(_), channel.ClaimsEvent(_)
      | Error(_), channel.TaskManagerEvent(_)
      | Error(_), channel.PactMapEvent(_)
      | Error(_), channel.JsonOtEvent(_)
      | Error(_), channel.DirectoryEvent(_)
      | Error(_), channel.FifoWorkQueueEvent(_)
      | Error(_), channel.SequenceCrdtEvent(_)
      | Error(_), channel.RichTextOtEvent(_)
      | Error(_), channel.TextCrdtEvent(_)
      | Error(_), channel.TreeEvent(_)
      | Error(_), channel.TreeCommitApplied(_, _, _, _)
      | Error(_), channel.TreeCommitSettled(_, _)
      -> Error(Nil)
    }
  })
}

/// Bootstrap two clients and attach a FIFO work queue created by A, driving
/// A's attach operations through both cores so their watermarks match. Returns
/// the two cores and the next sequence number.
fn attached_pair() -> #(Core, Core, Int) {
  let core_a =
    bootstrap(id_a)
    |> runtime_core.create_detached(
      fifo_work_queue_address,
      channel.InitFifoWorkQueue,
    )
    |> expect.to_be_ok
  let #(core_a, attach_out) =
    expect_ok(runtime_core.set(
      core_a,
      "watershed/root",
      "q",
      handle.encode_handle(fifo_work_queue_address),
    ))

  let core_b = bootstrap(id_b)
  list.fold(attach_out, #(core_a, core_b, 1), fn(acc, out) {
    let #(core_a, core_b, sequence_number) = acc
    let sequenced = sequenced_message(id_a, sequence_number + 1, out)
    let #(core_a, _) = ingest(core_a, sequenced)
    let #(core_b, _) = ingest(core_b, sequenced)
    #(core_a, core_b, sequence_number + 1)
  })
}

/// Sequence `out` to both cores in order, keeping the A/B identities stable.
/// `author` names the submitting client; that core acks its own operation while
/// the other applies it remotely. Returns both cores (A, B order), the advanced
/// sequence number, and the events the *author*'s core produced.
fn drive(
  core_a: Core,
  core_b: Core,
  author: String,
  sequence_number: Int,
  out: wire.OutboundOperation,
) -> #(Core, Core, Int, List(#(String, channel.ChannelEvent))) {
  let sequenced = sequenced_message(author, sequence_number + 1, out)
  let #(core_a, ingested_a) = ingest(core_a, sequenced)
  let #(core_b, ingested_b) = ingest(core_b, sequenced)
  let author_events = case author == id_a {
    True -> ingested_a.events
    False -> ingested_b.events
  }
  #(core_a, core_b, sequence_number + 1, author_events)
}

fn acquired_value(
  events: List(#(String, channel.ChannelEvent)),
) -> Result(String, Nil) {
  list.fold(events, Error(Nil), fn(found, tagged) {
    case found, tagged.1 {
      Ok(_), channel.MapEvent(_)
      | Ok(_), channel.CounterEvent(_)
      | Ok(_), channel.PnCounterEvent(_)
      | Ok(_), channel.GCounterEvent(_)
      | Ok(_), channel.LwwRegisterEvent(_)
      | Ok(_), channel.LwwMapEvent(_)
      | Ok(_), channel.MvRegisterEvent(_)
      | Ok(_), channel.OrMapEvent(_)
      | Ok(_), channel.OrSetEvent(_)
      | Ok(_), channel.GSetEvent(_)
      | Ok(_), channel.TwoPSetEvent(_)
      | Ok(_), channel.RegisterMapEvent(_)
      | Ok(_), channel.ClaimsEvent(_)
      | Ok(_), channel.TaskManagerEvent(_)
      | Ok(_), channel.PactMapEvent(_)
      | Ok(_), channel.JsonOtEvent(_)
      | Ok(_), channel.DirectoryEvent(_)
      | Ok(_), channel.FifoWorkQueueEvent(_)
      | Ok(_), channel.SequenceCrdtEvent(_)
      | Ok(_), channel.RichTextOtEvent(_)
      | Ok(_), channel.TextCrdtEvent(_)
      | Ok(_), channel.TreeEvent(_)
      | Ok(_), channel.TreeCommitApplied(_, _, _, _)
      | Ok(_), channel.TreeCommitSettled(_, _)
      -> found
      Error(_),
        channel.FifoWorkQueueEvent(fifo_work_queue_kernel.Acquired(value, _, _))
      -> Ok(json.to_string(value))
      Error(_), channel.MapEvent(_)
      | Error(_), channel.CounterEvent(_)
      | Error(_), channel.PnCounterEvent(_)
      | Error(_), channel.GCounterEvent(_)
      | Error(_), channel.LwwRegisterEvent(_)
      | Error(_), channel.LwwMapEvent(_)
      | Error(_), channel.MvRegisterEvent(_)
      | Error(_), channel.OrMapEvent(_)
      | Error(_), channel.OrSetEvent(_)
      | Error(_), channel.GSetEvent(_)
      | Error(_), channel.TwoPSetEvent(_)
      | Error(_), channel.RegisterMapEvent(_)
      | Error(_), channel.ClaimsEvent(_)
      | Error(_), channel.TaskManagerEvent(_)
      | Error(_), channel.PactMapEvent(_)
      | Error(_), channel.JsonOtEvent(_)
      | Error(_), channel.DirectoryEvent(_)
      | Error(_), channel.FifoWorkQueueEvent(_)
      | Error(_), channel.SequenceCrdtEvent(_)
      | Error(_), channel.RichTextOtEvent(_)
      | Error(_), channel.TextCrdtEvent(_)
      | Error(_), channel.TreeEvent(_)
      | Error(_), channel.TreeCommitApplied(_, _, _, _)
      | Error(_), channel.TreeCommitSettled(_, _)
      -> Error(Nil)
    }
  })
}
