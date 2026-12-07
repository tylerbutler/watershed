import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import test_support/expect
import watershed/channel
import watershed/crdt_core
import watershed/crdt_relay
import watershed/crdt_state_transfer
import watershed/crdt_wire
import watershed/p2p
import watershed/sha256

pub fn issue36_small_candidate_preserves_ordinary_envelope_under_wrapper_ceiling_test() -> Nil {
  let #(envelope, payload) = publication()
  let padded =
    string.drop_end(envelope, 1)
    <> ",\"padding\":\""
    <> string.repeat("\\\"", 90_000)
    <> "\"}"
  let relay = admitted(admitted(crdt_relay.new_relay(), 1, "alpha"), 2, "beta")
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(_, actions, tag) = crdt_relay.serve(relay, 1, padded)
  tag |> expect.to_equal("state")
  let assert [frame] =
    list.filter_map(actions, fn(action) {
      case action {
        crdt_relay.Send(2, crdt_relay.Frame(_, raw) as frame) -> {
          raw |> expect.to_equal(padded)
          Ok(frame)
        }
        _ -> Error(Nil)
      }
    })
  let encoded = crdt_relay.server_to_string(frame)
  { bit_array.byte_size(bit_array.from_string(encoded)) > 262_144 }
  |> expect.to_be_true()
  { bit_array.byte_size(bit_array.from_string(encoded)) <= 1_572_919 }
  |> expect.to_be_true()
  crdt_relay.decode_server(encoded) |> expect.to_equal(Ok(frame))
  actions
  |> list.any(fn(action) {
    case action {
      crdt_relay.SendState(..) -> True
      _ -> False
    }
  })
  |> expect.to_be_false()
}

const room = "prefix-checkpoint"

fn document(replica: String) -> crdt_core.Document {
  let assert Ok(document) =
    crdt_core.new(crdt_core.config(
      room: room,
      compatibility: "prefix-test/v1",
      replica: replica,
      session: replica <> "-session",
      root: p2p.kind_init(p2p.pn_counter_root()),
    ))
  document
}

fn admitted(
  relay: crdt_relay.Relay,
  id: Int,
  replica: String,
) -> crdt_relay.Relay {
  let document = document(replica)
  let assert Ok(hello) =
    crdt_core.encode(document, crdt_core.hello_message(document))
  let #(relay, _) = crdt_relay.handle_frame(relay, id, hello)
  let #(relay, _) =
    crdt_relay.handle_frame(
      relay,
      id,
      "{\"type\":\"supports\",\"checkpointRequests\":true,"
        <> "\"state_chunks_v1\":true,\"checkpoint_prefix_v1\":true}",
    )
  relay
}

fn publication() -> #(String, String) {
  let document = document("alpha")
  let assert Ok(message) = crdt_core.state_message(document)
  let assert Ok(envelope) = crdt_core.encode(document, message)
  let assert Ok(payload) = crdt_wire.encode_message(message)
  #(envelope, json.to_string(payload))
}

fn proof(payload: String, watermark: Int) -> String {
  let assert Ok(digest) = crdt_core.digest(document("alpha"))
  proof_using(payload, watermark, digest)
}

fn proof_using(payload: String, watermark: Int, digest: String) -> String {
  json.to_string(
    json.object([
      #("type", json.string("checkpointProof")),
      #("publicationId", json.string("alpha-session:1")),
      #("epoch", json.int(1)),
      #("digest", json.string(digest)),
      #("upTo", json.int(watermark)),
      #(
        "totalBytes",
        json.int(bit_array.byte_size(bit_array.from_string(payload))),
      ),
      #("sha256", json.string(sha256.hex(payload))),
    ]),
  )
}

fn commit() -> String {
  "{\"type\":\"checkpointCommit\",\"publicationId\":\"alpha-session:1\",\"epoch\":1}"
}

fn durable(actions: List(crdt_relay.Action)) -> List(String) {
  crdt_relay.render_storage(actions)
  |> list.flat_map(fn(action) { action.2 })
}

pub fn issue36_completed_checkpoint_chunks_repeat_receipts_without_publication_test() -> Nil {
  let #(_, payload) = publication()
  let assert Ok([chunk]) =
    crdt_state_transfer.split(payload, "alpha-session:1", 16_384)
  let assert Ok(raw) =
    crdt_wire.envelope_to_string(crdt_wire.Envelope(
      room,
      "alpha",
      "alpha-session",
      crdt_wire.StateChunk(chunk),
    ))
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, raw)
  let original = crdt_relay.replayable(relay, room)
  let #(relay, actions, tag) = crdt_relay.serve(relay, 1, raw)
  tag |> expect.to_equal("stateChunk")
  actions
  |> expect.to_equal([
    crdt_relay.Send(
      1,
      crdt_relay.PrefixResult(
        2,
        "alpha-session:1",
        1,
        2,
        "",
        crdt_relay.PublicationReady,
      ),
    ),
  ])
  crdt_relay.replayable(relay, room) |> expect.to_equal(original)
  let #(relay, committed, _) = crdt_relay.serve(relay, 1, commit())
  let expected =
    list.filter(committed, fn(action) {
      case action {
        crdt_relay.Send(_, crdt_relay.PrefixResult(..)) -> True
        _ -> False
      }
    })
  let #(_, repeated, tag) = crdt_relay.serve(relay, 1, raw)
  tag |> expect.to_equal("stateChunk")
  repeated |> expect.to_equal(expected)
}

pub fn issue36_retained_resolved_candidates_remain_resolved_after_restart_test() -> Nil {
  let #(envelope, payload) = publication()
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, commit())
  let next_proof = fn(id, epoch) {
    crdt_relay.control_to_string(
      crdt_relay.CheckpointProof(crdt_relay.FrozenProof(
        id,
        epoch,
        checked_digest(),
        0,
        bit_array.byte_size(bit_array.from_string(payload)),
        sha256.hex(payload),
      )),
    )
  }
  let #(relay, _, _) =
    crdt_relay.serve(relay, 1, next_proof("alpha-session:2", 2))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, actions, _) =
    crdt_relay.serve(
      relay,
      1,
      crdt_relay.control_to_string(crdt_relay.CheckpointCommit(
        "alpha-session:2",
        2,
      )),
    )
  let assert [lines] =
    list.filter_map(actions, fn(action) {
      case action {
        crdt_relay.Compact(_, lines) -> Ok(lines)
        _ -> Error(Nil)
      }
    })
  let restarted = crdt_relay.replay(crdt_relay.new_relay(), room, lines)
  crdt_relay.replayable(restarted, room)
  |> expect.to_equal(crdt_relay.replayable(relay, room))
  crdt_relay.attested_digest(restarted, room) |> expect.to_equal("")
  let restarted = admitted(restarted, 7, "alpha")
  let #(restarted, _, tag) =
    crdt_relay.serve(restarted, 7, next_proof("alpha-session:3", 3))
  tag |> expect.to_equal("checkpointProof")
  let #(_, pending, _) = crdt_relay.serve(restarted, 7, envelope)
  let restarted =
    crdt_relay.replay(
      crdt_relay.new_relay(),
      room,
      list.append(lines, durable(pending)),
    )
    |> admitted(9, "alpha")
  let #(_, _, tag) =
    crdt_relay.serve(restarted, 9, next_proof("alpha-session:4", 4))
  tag |> expect.to_equal("rejected:checkpointBlocked")
}

fn checked_digest() -> String {
  let assert Ok(digest) = crdt_core.digest(document("alpha"))
  digest
}

pub fn issue36_conflicting_completed_chunk_preserves_durable_candidate_test() -> Nil {
  let #(_, payload) = publication()
  let assert Ok([chunk]) =
    crdt_state_transfer.split(payload, "alpha-session:1", 16_384)
  let encode = fn(chunk) {
    let assert Ok(raw) =
      crdt_wire.envelope_to_string(crdt_wire.Envelope(
        room,
        "alpha",
        "alpha-session",
        crdt_wire.StateChunk(chunk),
      ))
    raw
  }
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, encode(chunk))
  let original = crdt_relay.replayable(relay, room)
  let invalid =
    crdt_wire.Chunk(
      ..chunk,
      data: bit_array.base64_encode(
        bit_array.from_string(string.repeat("x", chunk.total_bytes)),
        True,
      ),
    )
  let #(relay, rejected, tag) = crdt_relay.serve(relay, 1, encode(invalid))
  tag |> expect.to_equal("rejected:malformed")
  durable(rejected) |> expect.to_equal([])
  crdt_relay.replayable(relay, room) |> expect.to_equal(original)
  let relay = admitted(relay, 2, "beta")
  let #(_, _, tag) = crdt_relay.serve(relay, 2, proof(payload, 0))
  tag |> expect.to_equal("rejected:checkpointOccupied")
}

pub fn issue36_publication_requires_negotiated_frozen_proof_test() -> Nil {
  let document = document("alpha")
  let assert Ok(hello) =
    crdt_core.encode(document, crdt_core.hello_message(document))
  let #(relay, _) = crdt_relay.handle_frame(crdt_relay.new_relay(), 1, hello)
  let #(envelope, _) = publication()
  let #(next, actions, tag) = crdt_relay.serve(relay, 1, envelope)
  tag |> expect.to_equal("rejected:checkpointUnsupported")
  durable(actions) |> expect.to_equal([])
  crdt_relay.replayable(next, room) |> expect.to_equal([])
}

pub fn issue36_later_traffic_does_not_revoke_a_durable_prefix_on_restart_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, resolution, _) = crdt_relay.serve(relay, 1, commit())
  let assert [#(_, "append", _), #(_, "compact", compacted)] =
    crdt_relay.render_storage(resolution)
  let relay = admitted(relay, 2, "beta")
  let assert Ok(#(beta, outcome)) =
    crdt_core.edit(
      document("beta"),
      crdt_wire.root_address,
      channel.PnCounterEdit(3),
    )
  let assert [message] = outcome.broadcast
  let assert Ok(delta) = crdt_core.encode(beta, message)
  let #(_, traffic, _) = crdt_relay.serve(relay, 2, delta)
  let restarted =
    crdt_relay.replay(
      crdt_relay.new_relay(),
      room,
      list.append(compacted, durable(traffic)),
    )
  crdt_relay.checkpoint_order(restarted, room) |> expect.to_equal(2)
  crdt_relay.attested_digest(restarted, room) |> expect.to_equal("")
  crdt_relay.replayable(restarted, room) |> expect.to_equal([envelope, delta])
  let restarted = admitted(restarted, 3, "alpha")
  let assert Ok(request) =
    crdt_core.encode(document("alpha"), crdt_core.state_request_message())
  let #(restarted, _) = crdt_relay.handle_frame(restarted, 3, request)
  let #(_, _, tag) = crdt_relay.serve(restarted, 3, proof(payload, 4))
  tag |> expect.to_equal("checkpointProof")
}

pub fn issue36_durable_candidates_validate_payload_and_owner_binding_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(_, actions, _) = crdt_relay.serve(relay, 1, envelope)
  let assert [line] = durable(actions)
  crdt_relay.string_to_record(line) |> expect.to_be_ok()
  let corruptions = [
    string.replace(line, sha256.hex(payload), string.repeat("0", 64)),
    string.replace(line, "\"from\":\"alpha\"", "\"from\":\"beta\""),
    string.replace(line, "\"s\":\"alpha-session\"", "\"s\":\"beta-session\""),
    string.replace(line, "\\\"v\\\":1", "\\\"v\\\":2"),
  ]
  list.each(corruptions, fn(corrupted) {
    { corrupted != line } |> expect.to_be_true()
    crdt_relay.string_to_record(corrupted) |> expect.to_be_error()
    let restarted = crdt_relay.replay(crdt_relay.new_relay(), room, [corrupted])
    let restarted = admitted(restarted, 3, "alpha")
    let #(_, writes, tag) = crdt_relay.serve(restarted, 3, proof(payload, 0))
    tag |> expect.to_equal("rejected:checkpointBlocked")
    durable(writes) |> expect.to_equal([])
    Nil
  })
}

pub fn issue36_small_chunked_payload_keeps_its_exact_durable_bytes_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(_, payload) = publication()
  let payload = payload <> string.repeat(" ", 3000)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let assert Ok(chunks) =
    crdt_state_transfer.split(payload, "alpha-session:1", 1024)
  let #(relay, stored) =
    list.fold(chunks, #(relay, []), fn(acc, chunk) {
      let assert Ok(raw) =
        crdt_wire.envelope_to_string(crdt_wire.Envelope(
          room,
          "alpha",
          "alpha-session",
          crdt_wire.StateChunk(chunk),
        ))
      let #(relay, actions, _) = crdt_relay.serve(acc.0, 1, raw)
      #(relay, list.append(acc.1, durable(actions)))
    })
  let assert [line] = stored
  crdt_relay.string_to_record(line) |> expect.to_be_ok()
  let assert [envelope] = crdt_relay.replayable(relay, room)
  string.contains(envelope, payload) |> expect.to_be_true()
  let restarted = crdt_relay.replay(crdt_relay.new_relay(), room, stored)
  crdt_relay.replayable(restarted, room) |> expect.to_equal([envelope])
}

pub fn issue36_resolved_prefixes_cannot_allocate_unbounded_retained_candidates_test() -> Nil {
  let assert Ok(#(beta, outcome)) =
    crdt_core.edit(
      document("beta"),
      crdt_wire.root_address,
      channel.PnCounterEdit(1),
    )
  let assert [message] = outcome.broadcast
  let assert Ok(delta) = crdt_core.encode(beta, message)
  let lines =
    list.repeat(Nil, crdt_relay.max_room_records)
    |> list.index_map(fn(_, index) {
      crdt_relay.record_to_string(crdt_relay.TrafficRecord(
        index + 1,
        "beta-session",
        delta,
      ))
    })
  let relay = crdt_relay.replay(crdt_relay.new_relay(), room, lines)
  let relay = admitted(relay, 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, tag) = crdt_relay.serve(relay, 1, proof(payload, 0))
  tag |> expect.to_equal("checkpointProof")
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, commit())
  let retained = crdt_relay.replayable(relay, room)
  list.length(retained) |> expect.to_equal(crdt_relay.max_room_records + 1)
  let #(next, writes, tag) = crdt_relay.serve(relay, 1, proof(payload, 0))
  tag |> expect.to_equal("rejected:roomAtCapacity")
  durable(writes) |> expect.to_equal([])
  crdt_relay.replayable(next, room) |> expect.to_equal(retained)
}

pub fn issue36_a_completed_candidate_occupies_the_slot_until_durable_resolution_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, tag) = crdt_relay.serve(relay, 1, proof(payload, 0))
  tag |> expect.to_equal("checkpointProof")
  let #(relay, actions, tag) = crdt_relay.serve(relay, 1, envelope)
  tag |> expect.to_equal("state")
  list.length(durable(actions)) |> expect.to_equal(1)
  let before = crdt_relay.replayable(relay, room)
  let #(next, actions, tag) = crdt_relay.serve(relay, 1, proof(payload, 0))
  tag |> expect.to_equal("rejected:checkpointOccupied")
  durable(actions) |> expect.to_equal([])
  crdt_relay.replayable(next, room) |> expect.to_equal(before)
}

pub fn issue36_frozen_prefix_770_keeps_publication_771_and_concurrent_772_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let relay = admitted(relay, 2, "beta")
  let beta = document("beta")
  let assert Ok(#(beta, outcome)) =
    crdt_core.edit(beta, crdt_wire.root_address, channel.PnCounterEdit(1))
  let assert [message] = outcome.broadcast
  let assert Ok(delta) = crdt_core.encode(beta, message)
  let lines =
    list.repeat(Nil, 768)
    |> list.index_map(fn(_, index) {
      crdt_relay.record_to_string(crdt_relay.TrafficRecord(
        index + 3,
        "beta-session",
        delta,
      ))
    })
  let relay = crdt_relay.replay(relay, room, lines)
  let assert Ok(request) =
    crdt_core.encode(document("alpha"), crdt_core.state_request_message())
  let #(relay, _) = crdt_relay.handle_frame(relay, 1, request)
  let #(envelope, payload) = publication()
  let #(relay, _, tag) = crdt_relay.serve(relay, 1, proof(payload, 770))
  tag |> expect.to_equal("checkpointProof")
  let #(relay, candidate, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, traffic, _) = crdt_relay.serve(relay, 2, delta)
  let #(relay, resolution, tag) = crdt_relay.serve(relay, 1, commit())
  tag |> expect.to_equal("checkpointCommit")
  crdt_relay.replayable(relay, room) |> expect.to_equal([envelope, delta])
  crdt_relay.checkpoint_order(relay, room) |> expect.to_equal(771)
  crdt_relay.attested_digest(relay, room) |> expect.to_equal("")
  let stored =
    list.append(lines, list.append(durable(candidate), durable(traffic)))
  // Simulate a crash after the resolution append, before compaction.
  let assert [#(_, "append", marker), #(_, "compact", _)] =
    crdt_relay.render_storage(resolution)
  let restarted =
    crdt_relay.replay(crdt_relay.new_relay(), room, list.append(stored, marker))
  crdt_relay.replayable(restarted, room) |> expect.to_equal([envelope, delta])
  crdt_relay.checkpoint_order(restarted, room) |> expect.to_equal(771)
  crdt_relay.attested_digest(restarted, room) |> expect.to_equal("")
}

pub fn issue36_restart_preserves_an_unresolved_candidate_without_adoption_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, tag) = crdt_relay.serve(relay, 1, proof(payload, 0))
  tag |> expect.to_equal("checkpointProof")
  let #(_, candidate, _) = crdt_relay.serve(relay, 1, envelope)
  let restarted =
    crdt_relay.replay(crdt_relay.new_relay(), room, durable(candidate))
  let restarted = admitted(restarted, 2, "alpha")
  let #(next, actions, tag) = crdt_relay.serve(restarted, 2, commit())
  tag |> expect.to_equal("rejected:checkpointBlocked")
  durable(actions) |> expect.to_equal([])
  crdt_relay.replayable(next, room) |> expect.to_equal([envelope])
}

pub fn issue36_relay_chunks_publish_one_atomic_candidate_and_one_order_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(_, payload) = publication()
  let payload = payload <> string.repeat(" ", 280_000)
  let #(relay, _, tag) = crdt_relay.serve(relay, 1, proof(payload, 0))
  tag |> expect.to_equal("checkpointProof")
  let assert Ok(chunks) =
    crdt_state_transfer.split(payload, "alpha-session:1", 16_384)
  let #(relay, stored) =
    list.fold(chunks, #(relay, []), fn(acc, chunk) {
      let assert Ok(raw) =
        crdt_wire.envelope_to_string(crdt_wire.Envelope(
          room,
          "alpha",
          "alpha-session",
          crdt_wire.StateChunk(chunk),
        ))
      let #(relay, actions, tag) = crdt_relay.serve(acc.0, 1, raw)
      tag |> expect.to_equal("stateChunk")
      #(relay, list.append(acc.1, durable(actions)))
    })
  list.length(stored) |> expect.to_equal(1)
  crdt_relay.next_order(relay, room) |> expect.to_equal(3)
  let assert [envelope] = crdt_relay.replayable(relay, room)
  string.contains(envelope, payload) |> expect.to_be_true()
  let restarted = crdt_relay.replay(crdt_relay.new_relay(), room, stored)
  crdt_relay.replayable(restarted, room) |> expect.to_equal([envelope])
  let #(_, resolution, _) = crdt_relay.serve(relay, 1, commit())
  list.length(crdt_relay.render_storage(resolution)) |> expect.to_equal(2)
}

pub fn issue36_only_incomplete_proof_reservations_expire_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let relay = admitted(relay, 2, "beta")
  let #(envelope, payload) = publication()
  let #(incomplete, _, _) =
    crdt_relay.serve_at(relay, 1, proof(payload, 0), 100)
  let #(_, _, tag) =
    crdt_relay.serve_at(incomplete, 2, proof(payload, 0), 30_100)
  tag |> expect.to_equal("checkpointProof")
  let #(complete, _, _) = crdt_relay.serve_at(incomplete, 1, envelope, 101)
  let #(complete, _, tag) =
    crdt_relay.serve_at(complete, 2, proof(payload, 0), 30_100)
  tag |> expect.to_equal("rejected:checkpointOccupied")
  crdt_relay.replayable(complete, room) |> expect.to_equal([envelope])
}

pub fn issue36_publisher_loss_blocks_without_freeing_completed_bytes_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, _) = crdt_relay.disconnect(relay, 1)
  let relay = admitted(relay, 1, "alpha")
  let #(relay, actions, tag) = crdt_relay.serve(relay, 1, commit())
  tag |> expect.to_equal("rejected:checkpointBlocked")
  durable(actions) |> expect.to_equal([])
  crdt_relay.replayable(relay, room) |> expect.to_equal([envelope])
}

pub fn issue36_same_session_postfreeze_traffic_is_not_implicit_proof_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let #(envelope, payload) = publication()
  let #(relay, _, _) = crdt_relay.serve(relay, 1, proof(payload, 0))
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let document = document("alpha")
  let assert Ok(#(document, outcome)) =
    crdt_core.edit(document, crdt_wire.root_address, channel.PnCounterEdit(1))
  let assert [message] = outcome.broadcast
  let assert Ok(delta) = crdt_core.encode(document, message)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, delta)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, commit())
  crdt_relay.replayable(relay, room) |> expect.to_equal([envelope, delta])
  crdt_relay.attested_digest(relay, room) |> expect.to_equal("")
}

pub fn issue36_own_prefreeze_traffic_gets_a_durable_non_document_receipt_test() -> Nil {
  let relay = admitted(crdt_relay.new_relay(), 1, "alpha")
  let document = document("alpha")
  let assert Ok(#(document, outcome)) =
    crdt_core.edit(document, crdt_wire.root_address, channel.PnCounterEdit(1))
  let assert [message] = outcome.broadcast
  let assert Ok(delta) = crdt_core.encode(document, message)
  let #(relay, actions, _) = crdt_relay.serve(relay, 1, delta)
  let assert [crdt_relay.Append(_, _), ..] = actions
  let assert [#(1, receipt, "")] = crdt_relay.render_sockets(actions)
  receipt |> expect.to_equal("{\"type\":\"accepted\",\"order\":2}")
  let assert Ok(state) = crdt_core.state_message(document)
  let assert Ok(payload) = crdt_wire.encode_message(state)
  let assert Ok(digest) = crdt_core.digest(document)
  let #(relay, _, tag) =
    crdt_relay.serve(relay, 1, proof_using(json.to_string(payload), 2, digest))
  tag |> expect.to_equal("checkpointProof")
  let assert Ok(envelope) = crdt_core.encode(document, state)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, envelope)
  let #(relay, _, _) = crdt_relay.serve(relay, 1, commit())
  crdt_relay.replayable(relay, room) |> expect.to_equal([envelope])
  crdt_relay.attested_digest(relay, room) |> expect.to_equal(digest)
}
