//// The `crdt_relay_v1` protocol: the lane an optional sequencer opens
//// for CRDT documents, and the pure room state machine a relay runs it
//// with.
////
//// A relay is a durable fan-out point. It is not a sequencer for these
//// documents. It stamps a diagnostic order, it keeps a log that it can replay,
//// it broadcasts what it accepts, and it answers a `stateRequest` from what it
//// holds. It never merges, it never decides which of two replicas is correct,
//// and it never applies a kernel operation. Ordinary channel and delta
//// payloads stay opaque. A checkpoint requires complete framing, checksum,
//// State type, and payload-bound validation. The relay preserves the payload
//// bytes. Admission uses the protocol version, room, sender, session, and
//// message type from the envelope preamble.
////
//// ## The lane
////
//// One WebSocket, opened per document, distinct from any signaling lane
//// and from any legacy sequenced document lane. The relay speaks first:
////
//// ```json
//// {"type": "connected", "capabilities": {"crdt_relay_v1": true}}
//// ```
////
//// A client that does not receive `crdt_relay_v1` treats the endpoint as a
//// relay that it cannot use. Large State requires `state_chunks_v1`.
//// Checkpoint publication requires `checkpoint_prefix_v1`, including small
//// checkpoints. Unsupported publishers receive an explicit refusal.
////
//// After that, the client writes **bare encoded envelope strings** on the
//// document side. Those strings are `hello`, `channel`, `delta`,
//// `stateRequest`, `state`, `stateChunk`, and `digest`. The client also sends
//// support, frozen-proof, commit, and skip controls. The relay writes back:
////
//// ```json
//// {"type": "frame",    "order": 12, "envelope": "<the same string>"}
//// {"type": "attested", "order": 13, "digest": "<echo, or empty>"}
//// {"type": "error",    "reason": "...", "detail": "..."}
//// ```
////
//// `order` is a diagnostic value. It is outside the envelope, no code writes
//// it into one, and a client uses it only for delivery and proof controls.
//// The kernels, the message
//// ids, the digests, and the events are all computed as if that value did not
//// exist.
////
//// ## Frozen checkpoint publication
////
//// The publisher sends `checkpointProof` before State and `checkpointCommit`
//// after State. The proof fixes the publication id, owner/session, epoch,
//// payload length, SHA-256, digest, and accounted `upTo` watermark. The relay
//// validates the complete payload against that proof before durable acceptance.
//// Legacy `attest` cannot authorize an unsupported publication.
////
//// The relay sends `Accepted(order)` for own durable traffic from a
//// prefix-capable sender, only after storage succeeds. Accepted and prefix
//// results may advance live order evidence. They cannot change a frozen
//// watermark. Delivery accounting waits for complete State assembly and
//// merge, or a separately recorded explicit skip of a fully validated State.
////
//// Compaction retires only the proven frozen prefix. It retains later,
//// skipped, and unproven records, including own postfreeze traffic. State 771
//// may cover through 770 while traffic 772 arrives before commit. The relay
//// keeps candidate 771 and traffic 772; its current-room digest stays empty.
////
//// `PrefixResolved` identifies the frozen candidate. With unchanged local
//// published State it can restore durable-lane readiness with an empty
//// digest. It does not prove retained-tail or whole-room convergence.
////
//// Admission and authentication remain the checkpoint trust boundary. The
//// relay checks mechanical proof consistency; it cannot prove a kernel join.
//// A deployment supplies authentication. This protocol grants no recovery,
//// migration, takeover, or handoff authority.
////
//// ## Bounded State chunks
////
//// Transfer bytes encode one complete State payload. Each nonfinal chunk
//// matches the declared `chunkBytes`; the final chunk matches the exact
//// remainder. The target width is 16,384 raw bytes, with a 65,536-byte maximum.
//// The sender reduces width to fit the actual encoded transport limit.
//// Complete payloads have at most 16,777,216 bytes. Decoded channel snapshots
//// have at most 4,194,304 bytes.
////
//// A document reserves at most two incomplete transfers and 33,554,432
//// payload bytes, with one transfer per peer/session. Chunk metadata is
//// bounded at 1,024 records per transfer, 2,048 per document, and 4,096 per
//// relay. A relay reserves at most 33,554,432 assembly bytes and one
//// checkpoint publication per room. Validate totals before reservation.
//// Incomplete transfers expire after 30,000 ms. Disconnect and generation
//// replacement release volatile reservations, not completed durable candidates.
////
//// Relay input and decoded inner envelopes have a 262,144-byte cap. Encoded
//// server wrappers have a separate 1,572,919-byte cap. Check the wrapper before
//// parsing, then check the inner envelope. Ordinary small State stays an
//// ordinary envelope even when JSON escaping makes its wrapper larger.
////
//// ## Refusals, and why a client may skip
////
//// A relay accepts an envelope on its preamble alone, so it can hold an
//// envelope that no client will ever merge. Three examples: a delta for a
//// channel type that this build does not have, a frame from a replica whose
//// address does not name that replica, and a body that is correct JSON and has
//// no meaning to a kernel. Nothing on the relay can detect those conditions. A
//// client that stopped counting at such an entry could never attest again, and
//// that would stop the log, the checkpoint, and every `SequencedOnly` replica
//// in the room.
////
//// ```json
//// {"type": "skip", "order": 7}
//// ```
////
//// The client thus reports the exact order that it refused. The relay checks
//// that claim against the orders that it *sent that connection*, it records the
//// claim against that connection only, and it lets the next checkpoint of that
//// client proceed **without a delete of the entry**. The relay writes a skipped
//// record into the compaction beside the checkpoint, in order, and it replays
//// that record to every client afterwards, exactly as it was.
////
//// A skip means "this state does not contain that entry". That statement is a
//// reason to carry the entry, and not permission to drop it. A client that
//// cannot read something, and a client that reports a false claim, thus can
//// never make the history of the room shorter. A later authorized frozen
//// proof may cover readable traffic. Unproven State records stay blocked;
//// the relay does not infer proof from a merge.
////
//// The relay ignores a skip for an order that it never sent to that connection.
//// Such a claim can only come from a relay that stamped something that it did
//// not account for, and there is nothing to carry. The rule "a client cannot
//// decide the fate of an entry that it never saw" thus holds in both
//// directions.
////
//// ## The hard log bound
////
//// The live log of a room stops growing at `max_room_records`. Before the log
//// reaches that bound, the relay asks the attached clients that declared
//// support to checkpoint, with a `CheckpointRequest` frame. At the bound, the
//// relay permits one strict checkpoint reservation. A completed chunk transfer
//// counts as one publication. An unresolved candidate occupies that slot and
//// blocks another publication. Publisher loss or restart preserves completed
//// candidates as occupied and blocked. They never expire or get replaced.
//// The relay refuses every other
//// durable frame with `roomAtCapacity`, and it closes the sender of that frame.
//// The room thus bounds a flood from an admitted client. The other half of that
//// protection, which separates an attacker from a customer, belongs to the
//// deployment that admitted the client, and not to this module.
////
//// ## Durability
////
//// A `Storage` action is an append-only JSONL line, or a rewrite of a whole
//// file. The module emits a compaction only *after* the append that carries the
//// checkpoint that the compaction keeps. The data is thus durable in its new
//// position before the old position can go away. A service performs storage
//// before it commits the new registry or sends sockets. Storage failure stops
//// output. `replay` rebuilds a room without inferred owner or proof authority.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set
import gleam/string

import watershed/crdt_state_transfer
import watershed/crdt_wire
import watershed/p2p
import watershed/sha256

/// The capability that a relay must announce before a client can use it. An
/// endpoint that omits it is a sequencer without this lane. In `Auto` mode that
/// condition is a status, and it is not a failure.
pub const capability = "crdt_relay_v1"

/// The largest client frame and decoded inner envelope, in bytes.
/// Check encoded server wrappers against `max_server_frame_bytes`.
pub fn max_frame_bytes() -> Int {
  crdt_wire.default_limits().envelope_bytes
}

/// The maximum encoded server frame size. JSON can escape each inner byte
/// into six bytes. The remaining bytes cover bounded frame metadata.
pub fn max_server_frame_bytes() -> Int {
  6 * max_frame_bytes() + 55
}

const max_safe_order = 9_007_199_254_740_991

/// The number of clients that one room admits. A relay is not a mesh. It fans
/// out, and it does not connect every client to every other client. This limit
/// is thus much higher than the room limit of WebRTC. It exists to bound the
/// memory, and not to control a topology.
pub const max_room_clients = 32

/// The longest accepted room name, in UTF-8 bytes.
pub const max_room_bytes = 128

/// The longest session identifier that the module accepts, in UTF-8 bytes. A
/// client supplies the session, the relay holds it for the life of a
/// connection, and the relay writes it into every durable record. It thus has a
/// limit, for the same reason as a room name.
pub const max_session_bytes = 128

/// The largest number of skipped orders that one connection can hold at one
/// time. The relay removes from that list every order that the log of the room
/// no longer holds, and it does that every time a skip arrives and every time a
/// checkpoint lands. `max_room_records` also bounds the log itself. This value
/// is thus a backstop, and it is not a rule that a connection must meet. It is
/// `max_room_records` or more, so a client that refuses *every* entry in a
/// completely full room still does not get a closed connection for the number
/// of its claims.
///
/// It is still a real operational limit. The relay closes a connection that
/// reports more live skips than this number, with the reason `tooManySkips`,
/// and that client must connect again.
pub const max_client_skips = 1024

/// The hard bound on the *active log* of a room. The relay applies it **before**
/// an append, and not after one.
///
/// An admitted client that is alone in a room can write correct records, and no
/// other client is there to refuse them. 100 000 such records are 100 000 lines
/// on disk and 100 000 entries in the heap of this process, and the relay
/// replays all of them to the next client that attaches. The live log of a room
/// thus stops growing at this bound.
///
/// Before the log reaches the bound, the relay asks the compatible clients to
/// checkpoint. See `checkpoint_pressure_records`. If the log still reaches the
/// bound, the relay refuses the *sender* of the frame that would cross it, with
/// the reason `roomAtCapacity`, and it closes that connection. The relay
/// changes nothing that is already durable. A refusal at the bound writes
/// nothing and deletes nothing.
pub const max_room_records = 1024

/// The log size at which a room starts to ask for a checkpoint, instead of a
/// wait until it must refuse one. The value is three quarters of
/// `max_room_records`.
///
/// A room that reaches its hard bound with a correct client attached is a fault
/// of this repository, and not of that client. An ordinary editing session that
/// passes the bound must not stop in the middle of the work. At this mark the
/// relay thus sends a `CheckpointRequest` frame to every attached client that
/// declared that it understands one. A correct client answers with a
/// publication of its merged state and an attestation of that state, and the
/// relay then compacts the ordinary valid history of the room down to that one
/// record. The last quarter is the space in which the client can answer that
/// request.
pub const checkpoint_pressure_records = 768

/// The growth in the log of a room before that room asks again.
///
/// A request is idempotent for each connection: a client with one outstanding
/// request does not get a second one. The relay arms the request again only
/// after the log grows by this amount. A room under pressure thus sends
/// `(max_room_records - checkpoint_pressure_records) /
/// checkpoint_request_interval` rounds at most, before it starts to refuse. An
/// attacker thus cannot use a client that ignores those requests to generate
/// traffic.
pub const checkpoint_request_interval = 64

// ─────────────────────────────────────────────────────────────────────────────
// Frames
// ─────────────────────────────────────────────────────────────────────────────

/// Everything that a relay can send. The document traffic is in `Frame`, as the
/// encoded envelope of the sender. Every other constructor is a control frame,
/// and it carries no document data at all.
pub type ServerFrame {
  /// The greeting, which the relay writes at the moment that a socket opens.
  /// `supports` reports whether that greeting announced the capability of this
  /// lane. The wire carries an object of capabilities, and this client reads
  /// exactly one entry from that object. One `Bool` value thus survives the
  /// decode.
  Connected(supports: Bool, envelope_bytes: Int)
  /// One relayed envelope, with the diagnostic order outside it.
  Frame(order: Int, envelope: String)
  /// The end of the group of frames that a `stateRequest` produced. Without
  /// this frame, a client cannot separate "the relay replayed everything that
  /// it holds" from "the next entry has not arrived yet", and it would have to
  /// guess the moment at which to publish its merged state.
  Synced(order: Int)
  /// The answer to an `attest` frame. The value is the digest of the client,
  /// echoed back, when the content of the relay is exactly the state that the
  /// client published. It is the empty string in every other condition.
  Attested(order: Int, digest: String)
  /// A request to publish the merged state of the client and to attest it.
  ///
  /// The relay sends this frame to a connection that declared that it
  /// understands one. See `Supports`. It sends the frame only after the live
  /// log of a room passes `checkpoint_pressure_records`, and one time for each
  /// connection, until that connection publishes a `state` frame or the log
  /// grows by another `checkpoint_request_interval`.
  ///
  /// The frame carries nothing at all: no order, no digest, and no envelope. A
  /// client answers it from its *own* state, so nothing that a relay stamped
  /// can enter a document through this frame.
  CheckpointRequest
  Accepted(order: Int)
  PrefixResult(
    order: Int,
    publication_id: String,
    epoch: Int,
    checkpoint: Int,
    digest: String,
    status: PrefixStatus,
  )
  /// A refusal. This frame is terminal, and the relay closes the connection
  /// after it.
  Refused(reason: String, detail: String)
}

/// Everything that a client can send that is not an envelope.
pub type ControlFrame {
  Attest(digest: String, up_to: Int)
  CheckpointProof(proof: FrozenProof)
  CheckpointCommit(publication_id: String, epoch: Int)
  SupportsCapabilities(
    checkpoint_requests: Bool,
    state_chunks_v1: Bool,
    checkpoint_prefix_v1: Bool,
  )
  /// One delivered order that this client could not process. This frame is
  /// never a decision about a document. The relay learns *that* the client
  /// refused an entry, and it learns nothing about the reason.
  Skip(order: Int)
  /// The optional relay control features that this connection understands. The
  /// client sends this frame one time, after the `hello` frame that admits the
  /// connection.
  ///
  /// The relay never sends a `CheckpointRequest` frame to a client that does
  /// not send this frame. That rule makes the request safe to add to a lane
  /// that is already in use. An older client would treat an unknown server
  /// frame as a handshake violation, and that client never receives one.
  Supports(checkpoint_requests: Bool)
}

pub type PrefixStatus {
  PublicationReady
  PrefixResolved
  PublicationBlocked
}

pub type FrozenProof {
  FrozenProof(
    publication_id: String,
    epoch: Int,
    digest: String,
    up_to: Int,
    total_bytes: Int,
    checksum: String,
  )
}

/// One inbound frame, in its classified form. `Envelope` keeps the raw string
/// with the four preamble facts that admission needs, because the relay
/// forwards that string and not a new encoding of it.
pub type ClientFrame {
  Document(
    raw: String,
    room: String,
    from: String,
    session: String,
    message: MessageKind,
  )
  Control(frame: ControlFrame)
}

/// The envelope message types that this lane accepts. The list is closed on
/// purpose, and the module reads the `type` tag against it. `error` is not on
/// the list, because a relay is not a peer, and no client can refuse it.
pub type MessageKind {
  HelloMessage
  ChannelMessage
  DeltaMessage
  StateRequestMessage
  StateMessage
  StateChunkMessage
  DigestMessage
}

pub fn message_kind_to_string(kind: MessageKind) -> String {
  case kind {
    HelloMessage -> "hello"
    ChannelMessage -> "channel"
    DeltaMessage -> "delta"
    StateRequestMessage -> "stateRequest"
    StateMessage -> "state"
    StateChunkMessage -> "stateChunk"
    DigestMessage -> "digest"
  }
}

fn string_to_message_kind(raw: String) -> Result(MessageKind, Nil) {
  case raw {
    "hello" -> Ok(HelloMessage)
    "channel" -> Ok(ChannelMessage)
    "delta" -> Ok(DeltaMessage)
    "stateRequest" -> Ok(StateRequestMessage)
    "state" -> Ok(StateMessage)
    "stateChunk" -> Ok(StateChunkMessage)
    "digest" -> Ok(DigestMessage)
    _ -> Error(Nil)
  }
}

/// The reason that the module refused a frame. Every reason here is terminal.
/// The relay tells the connection the reason and then closes it, and the room
/// does not change.
pub type Refusal {
  FrameTooLarge(bytes: Int)
  Malformed(detail: String)
  UnsupportedMessage(tag: String)
  /// A document frame that arrived before the `hello` frame that admits the
  /// connection.
  NotAdmitted
  InvalidRoom(detail: String)
  RoomFull(limit: Int)
  /// A frame whose room, sender, or session is not the one that this
  /// connection was admitted with. This refusal isolates a client that speaks
  /// to the wrong room.
  IdentityChanged(detail: String)
  DuplicateSession(session: String)
  /// A connection reported more outstanding skips than the module permits.
  /// This limit bounds the memory, and the refusal is terminal for that
  /// connection only.
  TooManySkips(limit: Int)
  /// The live log of the room is at `max_room_records`, and this frame would
  /// have taken it past that bound. The refusal is terminal for the sender
  /// only. The durable records of the room do not change, and every other
  /// connection keeps its lane.
  RoomAtCapacity(limit: Int)
  OrderExhausted
  CheckpointUnsupported
  CheckpointOccupied
  CheckpointBlocked
}

pub fn refusal_parts(refusal: Refusal) -> #(String, String) {
  case refusal {
    FrameTooLarge(bytes) -> #(
      "frameTooLarge",
      int.to_string(bytes)
        <> " bytes exceeds the "
        <> int.to_string(max_frame_bytes())
        <> " byte limit",
    )
    Malformed(detail) -> #("malformed", detail)
    UnsupportedMessage(tag) -> #(
      "unsupportedMessage",
      tag <> " is not carried by " <> capability,
    )
    NotAdmitted -> #(
      "notAdmitted",
      "the first frame on a relay lane must be a hello envelope",
    )
    InvalidRoom(detail) -> #("invalidRoom", detail)
    RoomFull(limit) -> #(
      "roomFull",
      "the room already holds " <> int.to_string(limit) <> " clients",
    )
    IdentityChanged(detail) -> #("identityChanged", detail)
    DuplicateSession(session) -> #(
      "duplicateSession",
      session <> " is already attached to this room",
    )
    TooManySkips(limit) -> #(
      "tooManySkips",
      "a connection may hold at most " <> int.to_string(limit) <> " skips",
    )
    RoomAtCapacity(limit) -> #(
      "roomAtCapacity",
      "the room's live log already holds " <> int.to_string(limit) <> " records",
    )
    OrderExhausted -> #(
      "orderExhausted",
      "the room cannot allocate another safe integer order",
    )
    CheckpointUnsupported -> #(
      "checkpointUnsupported",
      "checkpoint publishers must negotiate checkpoint_prefix_v1",
    )
    CheckpointOccupied -> #(
      "checkpointOccupied",
      "the room already holds an unresolved checkpoint publication",
    )
    CheckpointBlocked -> #(
      "checkpointBlocked",
      "the durable publication has no live owner; recovery is not supported",
    )
  }
}

/// What a relay must do after a frame. Each action names a connection by the
/// integer id that the service assigned to it, so the state machine never holds
/// a socket. Each action also describes a storage operation and does not perform
/// it, so the state machine never holds a file handle.
pub type Action {
  Send(connection: Int, frame: ServerFrame)
  SendState(connection: Int, order: Int, source: crdt_state_transfer.Outgoing)
  /// Close a connection, after every `Send` action that the module already
  /// emitted for it.
  Close(connection: Int, reason: String)
  /// Append one JSONL line to the log of the room.
  Append(room: String, line: String)
  /// Replace the log of the room with exactly these lines. The module emits
  /// this action only after the `Append` action that carries the checkpoint
  /// that it keeps.
  Compact(room: String, lines: List(String))
}

// ─────────────────────────────────────────────────────────────────────────────
// Encoding
// ─────────────────────────────────────────────────────────────────────────────

pub fn server_to_json(frame: ServerFrame) -> Json {
  case frame {
    Connected(supports, envelope_bytes) ->
      json.object([
        #("type", json.string("connected")),
        #(
          "capabilities",
          json.object(case supports {
            True -> [
              #(capability, json.bool(True)),
              #("state_chunks_v1", json.bool(True)),
              #("checkpoint_prefix_v1", json.bool(True)),
            ]
            False -> []
          }),
        ),
        #("limits", json.object([#("envelopeBytes", json.int(envelope_bytes))])),
      ])
    Frame(order, envelope) ->
      json.object([
        #("type", json.string("frame")),
        #("order", json.int(order)),
        #("envelope", json.string(envelope)),
      ])
    Synced(order) ->
      json.object([
        #("type", json.string("synced")),
        #("order", json.int(order)),
      ])
    Attested(order, digest) ->
      json.object([
        #("type", json.string("attested")),
        #("order", json.int(order)),
        #("digest", json.string(digest)),
      ])
    CheckpointRequest ->
      json.object([#("type", json.string("checkpointRequest"))])
    Accepted(order) ->
      json.object([
        #("type", json.string("accepted")),
        #("order", json.int(order)),
      ])
    PrefixResult(order, id, epoch, checkpoint, digest, status) ->
      json.object([
        #("type", json.string("checkpointPrefixResult")),
        #("order", json.int(order)),
        #("publicationId", json.string(id)),
        #("epoch", json.int(epoch)),
        #("checkpoint", json.int(checkpoint)),
        #("digest", json.string(digest)),
        #(
          "status",
          json.string(case status {
            PublicationReady -> "published"
            PrefixResolved -> "resolved"
            PublicationBlocked -> "blocked"
          }),
        ),
      ])
    Refused(reason, detail) ->
      json.object([
        #("type", json.string("error")),
        #("reason", json.string(reason)),
        #("detail", json.string(detail)),
      ])
  }
}

pub fn server_to_string(frame: ServerFrame) -> String {
  json.to_string(server_to_json(frame))
}

pub fn control_to_string(frame: ControlFrame) -> String {
  case frame {
    CheckpointProof(proof) ->
      json.to_string(
        json.object([
          #("type", json.string("checkpointProof")),
          ..proof_fields(proof)
        ]),
      )
    CheckpointCommit(id, epoch) ->
      json.to_string(
        json.object([
          #("type", json.string("checkpointCommit")),
          #("publicationId", json.string(id)),
          #("epoch", json.int(epoch)),
        ]),
      )
    SupportsCapabilities(requests, chunks, prefix) ->
      json.to_string(
        json.object([
          #("type", json.string("supports")),
          #("checkpointRequests", json.bool(requests)),
          #("state_chunks_v1", json.bool(chunks)),
          #("checkpoint_prefix_v1", json.bool(prefix)),
        ]),
      )
    Attest(digest, up_to) ->
      json.to_string(
        json.object([
          #("type", json.string("attest")),
          #("digest", json.string(digest)),
          #("upTo", json.int(up_to)),
        ]),
      )
    Skip(order) ->
      json.to_string(
        json.object([
          #("type", json.string("skip")),
          #("order", json.int(order)),
        ]),
      )
    Supports(checkpoint_requests) ->
      json.to_string(
        json.object([
          #("type", json.string("supports")),
          #("checkpointRequests", json.bool(checkpoint_requests)),
        ]),
      )
  }
}

fn proof_fields(proof: FrozenProof) -> List(#(String, Json)) {
  [
    #("publicationId", json.string(proof.publication_id)),
    #("epoch", json.int(proof.epoch)),
    #("digest", json.string(proof.digest)),
    #("upTo", json.int(proof.up_to)),
    #("totalBytes", json.int(proof.total_bytes)),
    #("sha256", json.string(proof.checksum)),
  ]
}

/// The greeting that a compatible relay opens with.
pub fn connected_frame() -> ServerFrame {
  Connected(supports: True, envelope_bytes: max_frame_bytes())
}

// ─────────────────────────────────────────────────────────────────────────────
// Decoding
// ─────────────────────────────────────────────────────────────────────────────

type Preamble {
  Preamble(
    version: Int,
    room: String,
    from: String,
    session: String,
    message_type: String,
  )
}

/// Read the preamble of the envelope only. The decoder reads exactly one field
/// inside `message`, which is its `type` tag, and it never reads the payload of
/// that message. That rule keeps a relay outside the kernels.
fn preamble_decoder() -> Decoder(Preamble) {
  use version <- decode.field("v", decode.int)
  use room <- decode.field("room", decode.string)
  use from <- decode.field("from", decode.string)
  use session <- decode.field("session", decode.string)
  use message_type <- decode.subfield(["message", "type"], decode.string)
  decode.success(Preamble(version, room, from, session, message_type))
}

type ServerShape {
  ServerShape(
    kind: String,
    order: Int,
    envelope: String,
    digest: String,
    reason: String,
    detail: String,
    capabilities: Dict(String, Bool),
    envelope_bytes: Int,
  )
}

fn server_decoder() -> Decoder(ServerShape) {
  use kind <- decode.field("type", decode.string)
  use order <- decode.optional_field("order", 0, decode.int)
  use envelope <- decode.optional_field("envelope", "", decode.string)
  use digest <- decode.optional_field("digest", "", decode.string)
  use reason <- decode.optional_field("reason", "", decode.string)
  use detail <- decode.optional_field("detail", "", decode.string)
  use capabilities <- decode.optional_field(
    "capabilities",
    dict.new(),
    decode.dict(decode.string, decode.bool),
  )
  use envelope_bytes <- decode.optional_field(
    "limits",
    0,
    decode.optionally_at(["envelopeBytes"], 0, decode.int),
  )
  decode.success(ServerShape(
    kind,
    order,
    envelope,
    digest,
    reason,
    detail,
    capabilities,
    envelope_bytes,
  ))
}

/// Read one frame that a relay sent. This is the client half of the codec that
/// the relay encodes with, so the two cannot drift apart.
///
/// A relay that stamps nothing is valid. The function accepts a frame with no
/// top-level `type` field as a bare envelope, and it reports that frame with the
/// order `0`.
pub fn decode_server(raw: String) -> Result(ServerFrame, String) {
  use _ <- result.try(case byte_size(raw) <= max_server_frame_bytes() {
    True -> Ok(Nil)
    False -> Error("relay frame exceeds the server frame byte limit")
  })
  case json.parse(raw, server_decoder()) {
    Ok(shape) ->
      case shape.order >= 0 && shape.order <= max_safe_order {
        False -> Error("relay order is outside the safe integer range")
        True ->
          case shape.kind {
            "connected" ->
              Ok(Connected(
                supports: dict.get(shape.capabilities, capability) == Ok(True),
                envelope_bytes: shape.envelope_bytes,
              ))
            "frame" ->
              case shape.envelope {
                "" -> Error("a relay frame carried no envelope")
                envelope -> {
                  use _ <- result.try(check_server_envelope(envelope))
                  Ok(Frame(shape.order, envelope))
                }
              }
            "synced" -> Ok(Synced(shape.order))
            "attested" -> Ok(Attested(shape.order, shape.digest))
            "checkpointRequest" -> Ok(CheckpointRequest)
            "accepted" ->
              case shape.order > 0 {
                True -> Ok(Accepted(shape.order))
                False -> Error("accepted receipt requires a positive order")
              }
            "checkpointPrefixResult" ->
              json.parse(raw, prefix_result_decoder())
              |> result.replace_error("invalid checkpoint prefix result")
            "error" -> Ok(Refused(shape.reason, shape.detail))
            other -> Error("unknown relay frame " <> other)
          }
      }
    Error(_) -> {
      use _ <- result.try(check_server_envelope(raw))
      case json.parse(raw, preamble_decoder()) {
        Ok(_) -> Ok(Frame(0, raw))
        Error(_) -> Error("not a relay frame or a CRDT envelope")
      }
    }
  }
}

fn check_server_envelope(raw: String) -> Result(Nil, String) {
  case byte_size(raw) <= max_frame_bytes() {
    True -> Ok(Nil)
    False -> Error("inner envelope exceeds the envelope byte limit")
  }
}

/// Whether a `connected` frame announces the lane that this client uses.
pub fn supports_relay(frame: ServerFrame) -> Bool {
  case frame {
    Connected(supports, _) -> supports
    Frame(_, _)
    | Synced(_)
    | Attested(_, _)
    | CheckpointRequest
    | Accepted(_)
    | PrefixResult(..)
    | Refused(_, _) -> False
  }
}

type ControlShape {
  ControlShape(
    kind: String,
    digest: String,
    up_to: Int,
    order: Int,
    checkpoint_requests: Bool,
  )
}

fn control_decoder() -> Decoder(ControlShape) {
  use kind <- decode.field("type", decode.string)
  use digest <- decode.optional_field("digest", "", decode.string)
  use up_to <- decode.optional_field("upTo", 0, decode.int)
  use order <- decode.optional_field("order", 0, decode.int)
  use checkpoint_requests <- decode.optional_field(
    "checkpointRequests",
    False,
    decode.bool,
  )
  decode.success(ControlShape(kind, digest, up_to, order, checkpoint_requests))
}

fn safe_order(value: Int) -> Bool {
  value >= 0 && value <= max_safe_order
}

fn valid_publication(id: String, epoch: Int) -> Bool {
  id != "" && byte_size(id) <= 128 && epoch > 0 && safe_order(epoch)
}

fn valid_checksum(value: String) -> Bool {
  string.length(value) == 64
  && list.all(string.to_graphemes(value), fn(char) {
    string.contains("0123456789abcdef", char)
  })
}

fn proof_decoder() -> Decoder(FrozenProof) {
  use id <- decode.field("publicationId", decode.string)
  use epoch <- decode.field("epoch", decode.int)
  use digest <- decode.field("digest", decode.string)
  use up_to <- decode.field("upTo", decode.int)
  use total <- decode.field("totalBytes", decode.int)
  use checksum <- decode.field("sha256", decode.string)
  let proof = FrozenProof(id, epoch, digest, up_to, total, checksum)
  case
    valid_publication(id, epoch)
    && safe_order(up_to)
    && valid_checksum(digest)
    && valid_checksum(checksum)
    && total > 0
    && total <= crdt_wire.max_transfer_bytes
  {
    True -> decode.success(proof)
    False -> decode.failure(proof, "bounded immutable checkpoint proof")
  }
}

fn commit_decoder() -> Decoder(#(String, Int)) {
  use id <- decode.field("publicationId", decode.string)
  use epoch <- decode.field("epoch", decode.int)
  case valid_publication(id, epoch) {
    True -> decode.success(#(id, epoch))
    False -> decode.failure(#(id, epoch), "checkpoint publication identity")
  }
}

fn support_decoder() -> Decoder(#(Option(Bool), Option(Bool))) {
  use chunks <- decode.optional_field(
    "state_chunks_v1",
    None,
    decode.map(decode.bool, Some),
  )
  use prefix <- decode.optional_field(
    "checkpoint_prefix_v1",
    None,
    decode.map(decode.bool, Some),
  )
  decode.success(#(chunks, prefix))
}

pub fn server_capabilities(
  raw: String,
) -> Result(crdt_wire.Capabilities, String) {
  json.parse(raw, server_decoder())
  |> result.replace_error("invalid relay capabilities")
  |> result.map(fn(shape) {
    crdt_wire.Capabilities(
      dict.get(shape.capabilities, "state_chunks_v1") == Ok(True),
      dict.get(shape.capabilities, "checkpoint_prefix_v1") == Ok(True),
    )
  })
}

fn prefix_result_decoder() -> Decoder(ServerFrame) {
  use order <- decode.field("order", decode.int)
  use id <- decode.field("publicationId", decode.string)
  use epoch <- decode.field("epoch", decode.int)
  use checkpoint <- decode.field("checkpoint", decode.int)
  use digest <- decode.field("digest", decode.string)
  use status <- decode.field("status", decode.string)
  let parsed = case status {
    "published" -> Ok(PublicationReady)
    "resolved" -> Ok(PrefixResolved)
    "blocked" -> Ok(PublicationBlocked)
    _ -> Error(Nil)
  }
  case
    valid_publication(id, epoch)
    && safe_order(order)
    && safe_order(checkpoint)
    && { digest == "" || valid_checksum(digest) },
    parsed
  {
    True, Ok(status) ->
      decode.success(PrefixResult(order, id, epoch, checkpoint, digest, status))
    _, _ -> decode.failure(CheckpointRequest, "strict checkpoint prefix result")
  }
}

/// Classify one raw inbound frame.
///
/// A control frame is a JSON object with a top-level `type` field. A document
/// frame is a version 1 CRDT envelope, and it has no such field. That
/// difference is the whole test, and it is the reason that a relay never has to
/// guess.
pub fn decode_client(raw: String) -> Result(ClientFrame, Refusal) {
  use _ <- result.try(case int.compare(byte_size(raw), max_frame_bytes()) {
    order.Gt -> Error(FrameTooLarge(byte_size(raw)))
    order.Lt -> Ok(Nil)
    order.Eq -> Ok(Nil)
  })
  case json.parse(raw, control_decoder()) {
    Ok(ControlShape("checkpointProof", _, _, _, _)) ->
      json.parse(raw, proof_decoder())
      |> result.replace_error(Malformed("invalid frozen checkpoint proof"))
      |> result.map(fn(proof) { Control(CheckpointProof(proof)) })
    Ok(ControlShape("checkpointCommit", _, _, _, _)) ->
      json.parse(raw, commit_decoder())
      |> result.replace_error(Malformed("invalid checkpoint commit"))
      |> result.map(fn(pair) { Control(CheckpointCommit(pair.0, pair.1)) })
    Ok(ControlShape("attest", digest, up_to, _, _)) ->
      Ok(Control(Attest(digest: digest, up_to: up_to)))
    Ok(ControlShape("skip", _, _, order, _)) -> Ok(Control(Skip(order: order)))
    Ok(ControlShape("supports", _, _, _, checkpoint_requests)) ->
      case json.parse(raw, support_decoder()) {
        Ok(#(None, None)) -> Ok(Control(Supports(checkpoint_requests)))
        Ok(#(chunks, prefix)) ->
          Ok(
            Control(SupportsCapabilities(
              checkpoint_requests,
              option.unwrap(chunks, False),
              option.unwrap(prefix, False),
            )),
          )
        Error(_) -> Error(Malformed("invalid checkpoint capabilities"))
      }
    Ok(ControlShape(kind, _, _, _, _)) ->
      Error(Malformed("unknown control frame " <> kind))
    Error(_) -> decode_document(raw)
  }
}

fn decode_document(raw: String) -> Result(ClientFrame, Refusal) {
  use preamble <- result.try(
    json.parse(raw, preamble_decoder())
    |> result.replace_error(Malformed("not a v1 CRDT envelope")),
  )
  let Preamble(version, room, from, session, message_type) = preamble
  use _ <- result.try(case version == crdt_wire.protocol_version {
    True -> Ok(Nil)
    False ->
      Error(Malformed(
        "envelope is protocol v"
        <> int.to_string(version)
        <> ", not v"
        <> int.to_string(crdt_wire.protocol_version),
      ))
  })
  use _ <- result.try(
    case
      crdt_wire.valid_replica_id(from)
      && session != ""
      && byte_size(session) <= max_session_bytes
    {
      True -> Ok(Nil)
      False -> Error(Malformed("envelope has no usable sender identity"))
    },
  )
  use _ <- result.try(check_room(room))
  use kind <- result.try(
    string_to_message_kind(message_type)
    |> result.replace_error(UnsupportedMessage(message_type)),
  )
  use _ <- result.try(check_shape(raw, kind))
  Ok(Document(raw: raw, room: room, from: from, session: session, message: kind))
}

/// The inexpensive structural checks that a relay can make on a message
/// *without* a decode of a kernel payload.
///
/// Every check here reads a field that names or addresses a message. Those
/// fields are the id, the address, and the declared channel type of a delta, the
/// descriptor of a channel announcement, and the shape of the channel list of a
/// `state` message. No check here reads a `contents` field or a `snapshot`
/// field. Those two belong to the kernel, and they stay an opaque string all the
/// way to the log.
///
/// These checks are a *subset* of the checks that the decoder of `crdt_wire`
/// makes, and that is deliberate. A relay thus can never refuse an envelope that
/// a document would have accepted. The checks refuse the cheapest invalid input
/// at the socket, instead of a log, a replay, and a skip by every client
/// without an end. Four examples: a frame with a `delta` tag and no id, an
/// address that names no channel, a descriptor whose `createdBy` field
/// disagrees with its own address, and a `state` whose channels are not a list.
///
/// These checks do not remove every bad record. A correct delta whose operation
/// has no meaning to any kernel still enters the log, and it always will,
/// because only a merge could detect it.
fn check_shape(raw: String, kind: MessageKind) -> Result(Nil, Refusal) {
  case kind {
    StateChunkMessage ->
      crdt_wire.decode_envelope(raw, crdt_wire.default_limits())
      |> result.map(fn(_) { Nil })
      |> result.replace_error(Malformed("invalid state chunk"))
    HelloMessage -> shaped(raw, hello_shape(), "hello")
    DigestMessage -> shaped(raw, digest_shape(), "digest")
    StateMessage -> shaped(raw, state_shape(), "state")
    StateRequestMessage -> Ok(Nil)
    ChannelMessage -> {
      use #(address, channel_type, created_by) <- result.try(shape(
        raw,
        channel_shape(),
        "channel",
      ))
      use creator <- result.try(
        crdt_wire.address_creator(address)
        |> result.replace_error(Malformed(
          "channel names the invalid address " <> address,
        )),
      )
      case creator == created_by, channel_type != "" {
        False, _ ->
          Error(Malformed(
            "channel " <> address <> " claims a creator its address denies",
          ))
        _, False -> Error(Malformed("channel declares an empty channel type"))
        True, True -> Ok(Nil)
      }
    }
    DeltaMessage -> {
      use #(#(replica, counter), address, channel_type) <- result.try(shape(
        raw,
        delta_shape(),
        "delta",
      ))
      use _ <- result.try(
        crdt_wire.address_creator(address)
        |> result.replace_error(Malformed(
          "delta names the invalid address " <> address,
        )),
      )
      case crdt_wire.valid_replica_id(replica) && counter >= 0, channel_type {
        False, _ -> Error(Malformed("delta has an invalid message id"))
        _, "" -> Error(Malformed("delta declares an empty channel type"))
        _, _ -> Ok(Nil)
      }
    }
  }
}

fn shape(raw: String, decoder: Decoder(a), what: String) -> Result(a, Refusal) {
  json.parse(raw, decoder)
  |> result.replace_error(Malformed("malformed " <> what <> " message"))
}

fn shaped(
  raw: String,
  decoder: Decoder(a),
  what: String,
) -> Result(Nil, Refusal) {
  shape(raw, decoder, what) |> result.replace(Nil)
}

fn hello_shape() -> Decoder(#(String, String)) {
  use compatibility <- decode.subfield(
    ["message", "compatibility"],
    decode.string,
  )
  use root <- decode.subfield(["message", "root"], decode.string)
  decode.success(#(compatibility, root))
}

fn digest_shape() -> Decoder(String) {
  decode.at(["message", "digest"], decode.string)
}

/// The channels of a `state` message must be a list. The content of that list
/// belongs to a kernel. The elements stay dynamic values here, and this module
/// never reads them.
fn state_shape() -> Decoder(List(decode.Dynamic)) {
  decode.at(["message", "channels"], decode.list(decode.dynamic))
}

fn channel_shape() -> Decoder(#(String, String, String)) {
  use address <- decode.subfield(
    ["message", "descriptor", "address"],
    decode.string,
  )
  use channel_type <- decode.subfield(
    ["message", "descriptor", "channelType"],
    decode.string,
  )
  use created_by <- decode.subfield(
    ["message", "descriptor", "createdBy"],
    decode.string,
  )
  decode.success(#(address, channel_type, created_by))
}

fn delta_shape() -> Decoder(#(#(String, Int), String, String)) {
  use id <- decode.subfield(["message", "id"], message_id_shape())
  use address <- decode.subfield(["message", "address"], decode.string)
  use channel_type <- decode.subfield(["message", "channelType"], decode.string)
  decode.success(#(id, address, channel_type))
}

fn message_id_shape() -> Decoder(#(String, Int)) {
  use replica <- decode.field(0, decode.string)
  use counter <- decode.field(1, decode.int)
  decode.success(#(replica, counter))
}

fn byte_size(raw: String) -> Int {
  bit_array.byte_size(<<raw:utf8>>)
}

fn check_room(room: String) -> Result(Nil, Refusal) {
  case room == "", byte_size(room) > max_room_bytes {
    True, _ -> Error(InvalidRoom("room name is empty"))
    _, True ->
      Error(InvalidRoom(
        "room name is longer than " <> int.to_string(max_room_bytes) <> " bytes",
      ))
    False, False -> Ok(Nil)
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Durable records
// ─────────────────────────────────────────────────────────────────────────────

/// One line of the log of a room.
pub type LogRecord {
  CandidateRecord(
    order: Int,
    owner: String,
    session: String,
    envelope: String,
    proof: FrozenProof,
    skipped: List(Int),
  )
  PrefixRecord(
    order: Int,
    publication_id: String,
    epoch: Int,
    checkpoint: Int,
    digest: String,
    retained: List(Int),
  )
  /// A legacy full State record. It has no frozen proof.
  /// Replay preserves it without inferred publication authority.
  StateRecord(order: Int, session: String, envelope: String)
  /// A channel announcement or a delta.
  TrafficRecord(order: Int, session: String, envelope: String)
  /// The checkpoint marker of the room: the digest that a client attested,
  /// with the order of the `state` record that the attestation described.
  ///
  /// `checkpoint` survives a restart, and it says *which* `state` record of a
  /// log is the canonical record of the room. That record is the entry that a
  /// `stateRequest` rebuilds from. `digest` is current only while this marker
  /// is the newest record in the file. Anything that the relay logs after a
  /// checkpoint means that the checkpoint no longer describes the room. A
  /// marker that a later compaction rewrites carries `""` to report that, and
  /// it still names the canonical entry.
  DigestRecord(order: Int, digest: String, checkpoint: Int)
}

pub fn record_to_string(record: LogRecord) -> String {
  json.to_string(case record {
    CandidateRecord(order, owner, session, envelope, proof, skipped) ->
      json.object([
        #("o", json.int(order)),
        #("k", json.string("candidate")),
        #("from", json.string(owner)),
        #("s", json.string(session)),
        #("e", json.string(envelope)),
        #("p", json.object(proof_fields(proof))),
        #("skipped", json.array(skipped, json.int)),
      ])
    PrefixRecord(order, id, epoch, checkpoint, digest, retained) ->
      json.object([
        #("o", json.int(order)),
        #("k", json.string("prefix")),
        #("publicationId", json.string(id)),
        #("epoch", json.int(epoch)),
        #("c", json.int(checkpoint)),
        #("d", json.string(digest)),
        #("retained", json.array(retained, json.int)),
      ])
    StateRecord(order, session, envelope) ->
      json.object([
        #("o", json.int(order)),
        #("k", json.string("state")),
        #("s", json.string(session)),
        #("e", json.string(envelope)),
      ])
    TrafficRecord(order, session, envelope) ->
      json.object([
        #("o", json.int(order)),
        #("k", json.string("traffic")),
        #("s", json.string(session)),
        #("e", json.string(envelope)),
      ])
    DigestRecord(order, digest, checkpoint) ->
      json.object([
        #("o", json.int(order)),
        #("k", json.string("digest")),
        #("d", json.string(digest)),
        #("c", json.int(checkpoint)),
      ])
  })
}

type RawRecord {
  RawRecord(
    order: Int,
    kind: String,
    session: String,
    envelope: String,
    digest: String,
    checkpoint: Int,
  )
}

fn record_decoder() -> Decoder(RawRecord) {
  use order <- decode.field("o", decode.int)
  use kind <- decode.field("k", decode.string)
  use session <- decode.optional_field("s", "", decode.string)
  use envelope <- decode.optional_field("e", "", decode.string)
  use digest <- decode.optional_field("d", "", decode.string)
  // Optional, so a log written before checkpoint markers named their
  // entry still replays; `replay` falls back to the newest `state`
  // record when it reads a `0`.
  use checkpoint <- decode.optional_field("c", 0, decode.int)
  decode.success(RawRecord(order, kind, session, envelope, digest, checkpoint))
}

pub fn string_to_record(line: String) -> Result(LogRecord, Nil) {
  use _ <- result.try(case byte_size(line) <= max_record_bytes() {
    True -> Ok(Nil)
    False -> Error(Nil)
  })
  case json.parse(line, record_decoder()) {
    Error(_) -> Error(Nil)
    Ok(RawRecord(_, "candidate", _, _, _, _)) ->
      json.parse(line, candidate_record_decoder())
      |> result.replace_error(Nil)
    Ok(RawRecord(_, "prefix", _, _, _, _)) ->
      json.parse(line, prefix_record_decoder())
      |> result.replace_error(Nil)
    Ok(RawRecord(order, "state", session, envelope, _, _)) ->
      Ok(StateRecord(order, session, envelope))
    Ok(RawRecord(order, "traffic", session, envelope, _, _)) ->
      Ok(TrafficRecord(order, session, envelope))
    Ok(RawRecord(order, "digest", _, _, digest, checkpoint)) ->
      Ok(DigestRecord(order, digest, checkpoint))
    Ok(_) -> Error(Nil)
  }
}

fn max_record_bytes() -> Int {
  6 * { crdt_wire.max_transfer_bytes + 4096 } + 65_536
}

fn candidate_record_decoder() -> Decoder(LogRecord) {
  use order <- decode.field("o", decode.int)
  use owner <- decode.field("from", decode.string)
  use session <- decode.field("s", decode.string)
  use envelope <- decode.field("e", decode.string)
  use proof <- decode.field("p", proof_decoder())
  use skipped <- decode.field("skipped", decode.list(decode.int))
  let record = CandidateRecord(order, owner, session, envelope, proof, skipped)
  case
    order > proof.up_to
    && safe_order(order)
    && crdt_wire.valid_replica_id(owner)
    && session != ""
    && byte_size(session) <= max_session_bytes
    && list.length(skipped) <= max_client_skips
    && list.all(skipped, fn(skipped) { skipped > 0 && skipped <= proof.up_to })
  {
    True ->
      case validate_candidate_envelope(envelope, owner, session, proof) {
        Ok(_) -> decode.success(record)
        Error(_) ->
          decode.failure(
            record,
            "checkpoint payload integrity and owner binding",
          )
      }
    False -> decode.failure(record, "immutable bounded checkpoint candidate")
  }
}

fn validate_candidate_envelope(
  envelope: String,
  owner: String,
  session: String,
  proof: FrozenProof,
) -> Result(Nil, Nil) {
  use _ <- result.try(
    case
      byte_size(envelope)
      <= int.max(max_frame_bytes(), proof.total_bytes + 4096)
    {
      True -> Ok(Nil)
      False -> Error(Nil)
    },
  )
  use preamble <- result.try(
    json.parse(envelope, preamble_decoder()) |> result.replace_error(Nil),
  )
  let Preamble(version, room, from, admitted_session, kind) = preamble
  use _ <- result.try(
    case
      version == crdt_wire.protocol_version
      && string_to_message_kind(kind) == Ok(StateMessage)
      && from == owner
      && admitted_session == session
      && result.is_ok(check_room(room))
    {
      True -> Ok(Nil)
      False -> Error(Nil)
    },
  )
  use payload <- result.try(proven_candidate_payload(
    envelope,
    room,
    owner,
    session,
    proof,
  ))
  crdt_wire.decode_state_payload(payload, owner, crdt_wire.default_limits())
  |> result.map(fn(_) { Nil })
  |> result.replace_error(Nil)
}

fn proven_candidate_payload(
  envelope: String,
  room: String,
  owner: String,
  session: String,
  proof: FrozenProof,
) -> Result(String, Nil) {
  let prefix =
    "{\"v\":1,\"room\":"
    <> json.to_string(json.string(room))
    <> ",\"from\":"
    <> json.to_string(json.string(owner))
    <> ",\"session\":"
    <> json.to_string(json.string(session))
    <> ",\"message\":"
  let exact = case
    string.starts_with(envelope, prefix) && string.ends_with(envelope, "}")
  {
    True ->
      envelope |> string.drop_start(string.length(prefix)) |> string.drop_end(1)
    False -> ""
  }
  use payload <- result.try(
    case
      byte_size(exact) == proof.total_bytes
      && sha256.hex(exact) == proof.checksum,
      byte_size(envelope) <= max_frame_bytes()
    {
      True, _ -> Ok(exact)
      False, True -> state_payload(envelope) |> result.replace_error(Nil)
      False, False -> Error(Nil)
    },
  )
  use _ <- result.try(
    case
      byte_size(payload) == proof.total_bytes
      && sha256.hex(payload) == proof.checksum
    {
      True -> Ok(Nil)
      False -> Error(Nil)
    },
  )
  Ok(payload)
}

fn prefix_record_decoder() -> Decoder(LogRecord) {
  use order <- decode.field("o", decode.int)
  use id <- decode.field("publicationId", decode.string)
  use epoch <- decode.field("epoch", decode.int)
  use checkpoint <- decode.field("c", decode.int)
  use digest <- decode.field("d", decode.string)
  use retained <- decode.field("retained", decode.list(decode.int))
  let record = PrefixRecord(order, id, epoch, checkpoint, digest, retained)
  case
    order > 0
    && safe_order(order)
    && valid_publication(id, epoch)
    && checkpoint > 0
    && checkpoint < order
    && { digest == "" || valid_checksum(digest) }
    && list.length(retained) <= max_room_records + 1
    && list.all(retained, fn(held) { held > 0 && held < order })
    && list.contains(retained, checkpoint)
  {
    True -> decode.success(record)
    False -> decode.failure(record, "bounded checkpoint prefix resolution")
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// The relay
// ─────────────────────────────────────────────────────────────────────────────

type Entry {
  Entry(
    order: Int,
    session: String,
    envelope: String,
    state: Bool,
    /// The durable line that the relay appended for this entry, without a
    /// change.
    ///
    /// A compaction rewrites every line that it keeps. To hold the original
    /// line is thus the correct answer, because the record leaves exactly as it
    /// arrived, byte for byte. It is also the answer that does not encode the
    /// whole log of a room again.
    line: String,
    transfer: Option(Result(crdt_state_transfer.Outgoing, Refusal)),
  )
}

type Client {
  Client(
    from: String,
    session: String,
    /// The highest order that the relay *sent* to this connection. An
    /// attestation cannot claim to have processed further than this value,
    /// whatever number it carries. A client that survived a restart of the
    /// relay quotes a number from an order sequence that no longer exists. This
    /// field prevents that number from retiring an entry that the client never
    /// saw.
    delivered: Int,
    /// The orders that the relay sent to this connection, that the connection
    /// reported as unreadable, and that the log still holds. A checkpoint from
    /// this connection can land around those entries: the compaction carries
    /// them, and it does not retire them. No claim from another connection can
    /// do that for them. A skip for an order that the relay never delivered
    /// never enters this list.
    skipped: List(Int),
    /// Whether this connection reported that it understands a
    /// `CheckpointRequest` frame. The relay sends nothing of that kind to a
    /// connection that did not report it. A client that a developer wrote
    /// against an earlier build of this lane thus receives exactly the frames
    /// that it always received.
    supports_checkpoints: Bool,
    /// Whether this connection has a `CheckpointRequest` frame with no answer.
    /// There is one at a time. A room under pressure asks a client one time,
    /// and it asks again only after that client publishes a `state` frame, or
    /// after the log grows by another `checkpoint_request_interval`.
    checkpoint_requested: Bool,
    supports_chunks: Bool,
    supports_prefix: Bool,
  )
}

type Room {
  Room(
    /// A map from a connection id to the identity that the relay admitted it
    /// with.
    clients: Dict(Int, Client),
    /// The next diagnostic order to stamp.
    next_order: Int,
    /// Everything that the relay accepted and that an attested state does not
    /// contain yet, oldest first. This list is the *live replay lane*. A
    /// `stateRequest` receives it, and `max_room_records` bounds it.
    log: List(Entry),
    /// The digest that a client attested for the current checkpoint, or `""`.
    attested: String,
    /// The order that the relay wrote the digest record of the current
    /// checkpoint at. A compaction for another reason can thus rewrite that
    /// line without a change, and it does not drop the attestation of the
    /// room.
    attested_order: Int,
    /// The order of the `state` entry that the checkpoint of the room
    /// describes. The value is `0` for a room that has never checkpointed.
    ///
    /// That entry is the canonical state of the room, and a `stateRequest`
    /// rebuilds from it. This field outlives `attested`. Traffic that arrives
    /// after a checkpoint clears the digest, and the state that the checkpoint
    /// published is still the base that every later delta reads against.
    checkpoint_order: Int,
    /// The size of the live log at which the relay sent the last round of
    /// `CheckpointRequest` frames. The value is `0` for a room that has never
    /// asked. A room asks again only after its log grows another
    /// `checkpoint_request_interval` past this value. That rule bounds the
    /// number of requests that a flood can produce.
    pressure_at: Int,
    /// The number of `CheckpointRequest` frames that this room sent after the
    /// process started. This field is for metrics only.
    requests: Int,
    reservation: Option(Reservation),
    blocked: Bool,
    prefix_marker: Option(LogRecord),
    /// One durable resolution for each retained resolved candidate.
    resolutions: List(LogRecord),
  )
}

type Reservation {
  Reservation(
    proof: FrozenProof,
    owner: String,
    session: String,
    connection: Option(Int),
    state_order: Int,
    skipped: List(Int),
    started: Int,
  )
}

fn new_room() -> Room {
  Room(
    clients: dict.new(),
    next_order: 1,
    log: [],
    attested: "",
    attested_order: 0,
    checkpoint_order: 0,
    pressure_at: 0,
    requests: 0,
    reservation: None,
    blocked: False,
    prefix_marker: None,
    resolutions: [],
  )
}

pub opaque type Relay {
  /// `connections` maps the id of a socket to the room that the relay admitted
  /// it to. Every other fact about that connection is in the `clients` field of
  /// that room.
  Relay(
    rooms: Dict(String, Room),
    connections: Dict(Int, String),
    transfers: crdt_state_transfer.Pool,
    now: Int,
  )
}

pub fn new_relay() -> Relay {
  Relay(
    rooms: dict.new(),
    connections: dict.new(),
    transfers: crdt_state_transfer.new(crdt_state_transfer.RelayPublications),
    now: 0,
  )
}

/// The room names that the relay holds now, sorted. A room with a log stays
/// after its last client leaves. That behaviour makes a relay durable, and not
/// a hub.
pub fn room_names(relay: Relay) -> List(String) {
  dict.keys(relay.rooms) |> list.sort(string.compare)
}

/// The connections that the relay admitted to a room, sorted.
pub fn clients(relay: Relay, room: String) -> List(Int) {
  case dict.get(relay.rooms, room) {
    Ok(found) -> dict.keys(found.clients) |> list.sort(int.compare)
    Error(Nil) -> []
  }
}

/// The sessions that the relay admitted to a room, sorted.
pub fn sessions(relay: Relay, room: String) -> List(String) {
  case dict.get(relay.rooms, room) {
    Ok(found) ->
      dict.values(found.clients)
      |> list.map(fn(client) { client.session })
      |> list.sort(string.compare)
    Error(Nil) -> []
  }
}

/// The next order that a room stamps. The value is one more than the order of
/// the last accepted frame, and it is `1` for a room that has accepted no
/// frame.
pub fn next_order(relay: Relay, room: String) -> Int {
  case dict.get(relay.rooms, room) {
    Ok(found) -> found.next_order
    Error(Nil) -> 1
  }
}

/// The number of entries in the log of a room. After a successful attestation,
/// that number is the checkpoint with every entry that the attesting connection
/// reported as unreadable. It is `1` in the usual case, where there was no such
/// entry.
pub fn log_size(relay: Relay, room: String) -> Int {
  case dict.get(relay.rooms, room) {
    Ok(found) -> list.length(found.log)
    Error(Nil) -> 0
  }
}

/// The digest that a client attested for the checkpoint of the room. The value
/// is `""` when the room has never checkpointed, and when the room changed
/// after that checkpoint.
///
/// The digest describes the checkpoint *entry*, which is not always the whole
/// log. A log that also carries the entries that the attesting client could not
/// read holds more than this digest names, and a client that can read those
/// entries holds more than the digest too. That is the correct reading. The
/// other option is a digest that claims to cover records that no client
/// merged.
pub fn attested_digest(relay: Relay, room: String) -> String {
  case dict.get(relay.rooms, room) {
    Ok(found) -> found.attested
    Error(Nil) -> ""
  }
}

/// Every envelope that a `stateRequest` would replay, oldest first.
pub fn replayable(relay: Relay, room: String) -> List(String) {
  case dict.get(relay.rooms, room) {
    Ok(found) -> list.map(found.log, fn(entry) { entry.envelope })
    Error(Nil) -> []
  }
}

/// The orders that one connection reported as unreadable, and that the log of
/// its room still holds, sorted. This function is a diagnostic. A service makes
/// it available, so that an operator can see the exact entries that the relay
/// carries past a checkpoint, and the connection that reported each one. The
/// operator thus does not have to guess at the reason that the log of a room
/// does not become one line.
pub fn skipped_orders(relay: Relay, connection: Int) -> List(Int) {
  case client_of(relay, connection) {
    Error(Nil) -> []
    Ok(#(_room, client)) -> list.sort(client.skipped, int.compare)
  }
}

/// The room and the per-room record of an admitted connection. A connection in
/// `connections` is always in the `clients` field of its room, because `admit`
/// inserts both entries and `disconnect` removes both. The inner lookup thus
/// fails only for a broken relay, and it reports `Error(Nil)` for that.
fn client_of(relay: Relay, connection: Int) -> Result(#(String, Client), Nil) {
  use room <- result.try(dict.get(relay.connections, connection))
  use client <- result.try(dict.get(room_of(relay, room).clients, connection))
  Ok(#(room, client))
}

/// Every order that this room carries now, which means that the log still holds
/// it and that one attached connection or more reported that it cannot merge
/// it. The list is sorted, oldest first, and the log of the room bounds it. This
/// function is a diagnostic. An operator reads it to see the entries that a
/// checkpoint lands around, and the reason that the log of a room does not
/// become one line.
pub fn carried_orders(relay: Relay, room: String) -> List(Int) {
  case dict.get(relay.rooms, room) {
    Error(Nil) -> []
    Ok(found) -> carriage(found)
  }
}

/// The order of the `state` entry that the checkpoint of this room describes.
/// The value is `0` when the room has never checkpointed. That entry is the
/// canonical state of the room. An operator reads this value to see what a new
/// attachment would rebuild from.
pub fn checkpoint_order(relay: Relay, room: String) -> Int {
  case dict.get(relay.rooms, room) {
    Error(Nil) -> 0
    Ok(found) -> found.checkpoint_order
  }
}

/// The number of `CheckpointRequest` frames that this room sent after this
/// process started. This function is for metrics. A room whose count grows
/// while its log stays large is a room whose clients do not answer those
/// requests.
pub fn checkpoint_requests(relay: Relay, room: String) -> Int {
  case dict.get(relay.rooms, room) {
    Error(Nil) -> 0
    Ok(found) -> found.requests
  }
}

/// The connections in this room that have a `CheckpointRequest` frame with no
/// answer, sorted.
pub fn checkpoints_pending(relay: Relay, room: String) -> List(Int) {
  case dict.get(relay.rooms, room) {
    Error(Nil) -> []
    Ok(found) ->
      dict.to_list(found.clients)
      |> list.filter(fn(entry) { { entry.1 }.checkpoint_requested })
      |> list.map(fn(entry) { entry.0 })
      |> list.sort(int.compare)
  }
}

/// Whether this connection told the relay that it understands a
/// `CheckpointRequest` frame.
pub fn supports_checkpoints(relay: Relay, connection: Int) -> Bool {
  case client_of(relay, connection) {
    Error(Nil) -> False
    Ok(#(_room, client)) -> client.supports_checkpoints
  }
}

fn carriage(found: Room) -> List(Int) {
  let claimed = claimed_orders(found)
  found.log
  |> list.filter(fn(entry) { set.contains(claimed, entry.order) })
  |> list.map(fn(entry) { entry.order })
  |> list.sort(int.compare)
}

/// Every order that a connection in this room reported as unreadable, as a set.
/// A flooded room calls this function one time for each refusal, so the function
/// does not scan one list inside another. That choice is deliberate.
fn claimed_orders(found: Room) -> set.Set(Int) {
  dict.fold(found.clients, set.new(), fn(carried, _connection, client) {
    list.fold(client.skipped, carried, fn(carried, order) {
      set.insert(carried, order)
    })
  })
}

/// The orders that the live log of a room holds, as a set.
fn log_orders(found: Room) -> set.Set(Int) {
  list.fold(found.log, set.new(), fn(carried, entry) {
    set.insert(carried, entry.order)
  })
}

// ─────────────────────────────────────────────────────────────────────────────
// Connection lifecycle
// ─────────────────────────────────────────────────────────────────────────────

/// A socket opened. The relay writes first, so the capability negotiation ends
/// before a client sends anything.
pub fn connect(relay: Relay, connection: Int) -> #(Relay, List(Action)) {
  #(relay, [Send(connection, connected_frame())])
}

/// A socket closed, for any reason. A second call has no more effect, and the
/// function never changes the log. The durable content of a room outlives every
/// client in that room.
pub fn disconnect(relay: Relay, connection: Int) -> #(Relay, List(Action)) {
  case dict.get(relay.connections, connection) {
    Error(Nil) -> #(relay, [])
    Ok(room) -> {
      let rooms = case dict.get(relay.rooms, room) {
        Error(Nil) -> relay.rooms
        Ok(found) ->
          dict.insert(
            relay.rooms,
            room,
            Room(
              ..found,
              clients: dict.delete(found.clients, connection),
              reservation: case found.reservation {
                Some(reservation)
                  if reservation.connection == Some(connection)
                ->
                  case reservation.state_order > 0 {
                    True -> Some(Reservation(..reservation, connection: None))
                    False -> None
                  }
                other -> other
              },
            ),
          )
      }
      #(
        Relay(
          ..relay,
          rooms: rooms,
          connections: dict.delete(relay.connections, connection),
          transfers: case client_of(relay, connection) {
            Ok(#(_, client)) ->
              crdt_state_transfer.release(
                relay.transfers,
                crdt_state_transfer.Scope(
                  room,
                  client.from,
                  client.session,
                  connection,
                ),
              )
            Error(_) -> relay.transfers
          },
        ),
        [],
      )
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Frames
// ─────────────────────────────────────────────────────────────────────────────

/// Apply one raw frame from one connection.
pub fn handle_frame(
  relay: Relay,
  connection: Int,
  raw: String,
) -> #(Relay, List(Action)) {
  let #(relay, actions, _tag) = serve(relay, connection, raw)
  #(relay, actions)
}

/// `handle_frame`, with the tag of the frame.
///
/// The tag is the whole instrumentation of a relay. It is `hello`, `channel`,
/// `delta`, `stateRequest`, `state`, `digest`, `attest`, `skip`,
/// `skip:undelivered`, or `rejected:<reason>`. It comes from the `type` tag of
/// the envelope, and from whether the relay refused the frame. It never comes
/// from a payload.
pub fn serve_at(
  relay: Relay,
  connection: Int,
  raw: String,
  now: Int,
) -> #(Relay, List(Action), String) {
  let #(relay, expired) = expire_incomplete(relay, now)
  let #(relay, actions, tag) = serve(relay, connection, raw)
  #(relay, list.append(expired, actions), tag)
}

pub fn expire_incomplete(relay: Relay, now: Int) -> #(Relay, List(Action)) {
  let #(pool, _) = crdt_state_transfer.expire(relay.transfers, now)
  dict.fold(
    relay.rooms,
    #(Relay(..relay, now: now, transfers: pool), []),
    fn(acc, room, found) {
      case found.reservation {
        Some(reservation)
          if reservation.state_order == 0
          && now - reservation.started >= crdt_state_transfer.transfer_timeout
        -> {
          let relay = store(acc.0, room, Room(..found, reservation: None))
          case reservation.connection {
            Some(owner) -> {
              let #(relay, _) = disconnect(relay, owner)
              #(
                relay,
                list.append(acc.1, [
                  Send(
                    owner,
                    Refused(
                      "transferExpired",
                      "incomplete checkpoint transfer expired",
                    ),
                  ),
                  Close(owner, "transferExpired"),
                ]),
              )
            }
            None -> #(relay, acc.1)
          }
        }
        _ -> acc
      }
    },
  )
}

pub fn next_transfer_expiry(relay: Relay) -> Option(Int) {
  let first =
    relay.rooms
    |> dict.values
    |> list.filter_map(fn(found) {
      case found.reservation {
        Some(reservation) if reservation.state_order == 0 ->
          Ok(reservation.started + crdt_state_transfer.transfer_timeout)
        _ -> Error(Nil)
      }
    })
    |> list.sort(int.compare)
    |> list.first
  case first {
    Ok(at) -> Some(at)
    Error(_) -> None
  }
}

pub fn serve(
  relay: Relay,
  connection: Int,
  raw: String,
) -> #(Relay, List(Action), String) {
  case decode_client(raw) {
    Error(refusal) -> #(
      relay,
      refuse(connection, refusal),
      refusal_tag(refusal),
    )
    Ok(Control(frame)) ->
      case control(relay, connection, frame) {
        Ok(#(relay, actions, tag)) -> #(relay, actions, tag)
        Error(refusal) -> #(
          relay,
          refuse(connection, refusal),
          refusal_tag(refusal),
        )
      }
    Ok(Document(raw, room, from, session, message)) ->
      case admit(relay, connection, room, from, session, message) {
        Error(refusal) -> #(
          relay,
          refuse(connection, refusal),
          refusal_tag(refusal),
        )
        Ok(relay) ->
          serve_admitted(relay, connection, room, session, message, raw)
      }
  }
}

fn serve_admitted(
  relay: Relay,
  connection: Int,
  room: String,
  session: String,
  message: MessageKind,
  raw: String,
) -> #(Relay, List(Action), String) {
  let repeated = case message {
    StateChunkMessage ->
      repeated_publication_chunk(relay, connection, room, raw)
    _ -> Ok(None)
  }
  case repeated {
    Error(refusal) -> #(
      relay,
      refuse(connection, refusal),
      refusal_tag(refusal),
    )
    Ok(Some(actions)) -> #(relay, actions, "stateChunk")
    Ok(None) ->
      case capacity(relay, connection, room, message) {
        Error(refusal) -> #(
          relay,
          refuse(connection, refusal),
          refusal_tag(refusal),
        )
        Ok(Nil) ->
          case message {
            StateMessage ->
              case publish_candidate(relay, connection, room, raw) {
                Ok(#(relay, actions)) -> #(relay, actions, "state")
                Error(refusal) -> #(
                  relay,
                  refuse(connection, refusal),
                  refusal_tag(refusal),
                )
              }
            StateChunkMessage ->
              receive_state_chunk(relay, connection, room, raw)
            _ -> {
              let #(relay, actions) =
                route(relay, connection, room, session, message, raw)
              #(relay, actions, message_kind_to_string(message))
            }
          }
      }
  }
}

fn repeated_publication_chunk(
  relay: Relay,
  connection: Int,
  room: String,
  raw: String,
) -> Result(Option(List(Action)), Refusal) {
  use envelope <- result.try(
    crdt_wire.decode_envelope(raw, crdt_wire.default_limits())
    |> result.replace_error(Malformed("invalid checkpoint chunk")),
  )
  let assert crdt_wire.StateChunk(chunk) = envelope.message
  use #(_, client) <- result.try(
    client_of(relay, connection) |> result.replace_error(NotAdmitted),
  )
  let scope =
    crdt_state_transfer.Scope(room, client.from, client.session, connection)
  use cached <- result.try(
    crdt_state_transfer.completed_publication(relay.transfers, scope, chunk)
    |> result.replace_error(Malformed("completed checkpoint chunk changed")),
  )
  case cached {
    None -> Ok(None)
    Some(epoch) -> {
      let found = room_of(relay, room)
      use _ <- result.try(case found.blocked {
        True -> Error(CheckpointBlocked)
        False -> Ok(Nil)
      })
      use _ <- result.try(
        case client.supports_prefix && client.supports_chunks {
          True -> Ok(Nil)
          False -> Error(CheckpointUnsupported)
        },
      )
      case found.reservation {
        Some(reservation)
          if reservation.proof.publication_id == chunk.transfer_id
          && reservation.state_order == 0
        -> Ok(None)
        Some(reservation)
          if reservation.connection == Some(connection)
          && reservation.proof.publication_id == chunk.transfer_id
          && reservation.proof.epoch == epoch
          && reservation.state_order > 0
        ->
          Ok(
            Some([
              Send(
                connection,
                PrefixResult(
                  reservation.state_order,
                  chunk.transfer_id,
                  epoch,
                  reservation.state_order,
                  "",
                  PublicationReady,
                ),
              ),
            ]),
          )
        _ ->
          case found.prefix_marker {
            Some(PrefixRecord(order, id, previous_epoch, checkpoint, _, _))
              if id == chunk.transfer_id && previous_epoch == epoch
            ->
              case
                list.any(found.log, fn(entry) {
                  entry.order == checkpoint && entry.session == client.session
                })
              {
                True ->
                  Ok(
                    Some([
                      Send(
                        connection,
                        PrefixResult(
                          order,
                          id,
                          epoch,
                          checkpoint,
                          found.attested,
                          PrefixResolved,
                        ),
                      ),
                    ]),
                  )
                False -> Ok(Some([]))
              }
            _ -> Ok(Some([]))
          }
      }
    }
  }
}

/// Whether this durable frame fits in the bounded live log of this room.
///
/// The function checks the three message kinds that the relay logs. It does not
/// check a `hello` frame, a `digest` frame, or a `stateRequest` frame. The relay
/// stamps or answers those three and never appends them. A room at its bound
/// thus still admits a client, still answers a replay, and still carries a
/// digest. A correct client can therefore attach to a full room, refuse what it
/// cannot read, and empty that room.
fn capacity(
  relay: Relay,
  connection: Int,
  room: String,
  message: MessageKind,
) -> Result(Nil, Refusal) {
  use _ <- result.try(case message {
    StateRequestMessage -> Ok(Nil)
    _ -> check_order_capacity(room_of(relay, room))
  })
  case message {
    HelloMessage | DigestMessage | StateRequestMessage -> Ok(Nil)
    StateMessage | StateChunkMessage -> {
      use _ <- result.try(check_publication_slot(
        room_of(relay, room),
        connection,
      ))
      use _ <- result.try(case message, client_of(relay, connection) {
        StateChunkMessage, Ok(#(_, client)) ->
          case client.supports_chunks {
            True -> Ok(Nil)
            False -> Error(CheckpointUnsupported)
          }
        _, _ -> Ok(Nil)
      })
      Ok(Nil)
    }
    ChannelMessage | DeltaMessage ->
      case room_has_capacity(room_of(relay, room)) {
        True -> Ok(Nil)
        False -> Error(RoomAtCapacity(max_room_records))
      }
  }
}

fn check_order_capacity(room: Room) -> Result(Nil, Refusal) {
  case room.next_order > 0 && room.next_order <= max_safe_order {
    True -> Ok(Nil)
    False -> Error(OrderExhausted)
  }
}

fn refusal_tag(refusal: Refusal) -> String {
  "rejected:" <> refusal_parts(refusal).0
}

/// One control frame, with the tag of that frame.
fn control(
  relay: Relay,
  connection: Int,
  frame: ControlFrame,
) -> Result(#(Relay, List(Action), String), Refusal) {
  case frame {
    Attest(_, _) -> Error(CheckpointUnsupported)
    CheckpointProof(proof) -> {
      use #(relay, actions) <- result.try(freeze_checkpoint(
        relay,
        connection,
        proof,
      ))
      Ok(#(relay, actions, "checkpointProof"))
    }
    CheckpointCommit(id, epoch) -> {
      use #(relay, actions) <- result.try(resolve_checkpoint(
        relay,
        connection,
        id,
        epoch,
      ))
      Ok(#(relay, actions, "checkpointCommit"))
    }
    SupportsCapabilities(requests, chunks, prefix) -> {
      use #(relay, _) <- result.try(declare_support(relay, connection, requests))
      let assert Ok(#(room, client)) = client_of(relay, connection)
      let found = room_of(relay, room)
      Ok(#(
        store(
          relay,
          room,
          Room(
            ..found,
            clients: dict.insert(
              found.clients,
              connection,
              Client(..client, supports_chunks: chunks, supports_prefix: prefix),
            ),
          ),
        ),
        [],
        "supports",
      ))
    }
    Skip(order) -> {
      use #(relay, actions, honoured) <- result.try(skip(
        relay,
        connection,
        order,
      ))
      Ok(
        #(relay, actions, case honoured {
          True -> "skip"
          False -> "skip:undelivered"
        }),
      )
    }
    Supports(checkpoint_requests) -> {
      use #(relay, actions) <- result.try(declare_support(
        relay,
        connection,
        checkpoint_requests,
      ))
      Ok(#(relay, actions, "supports"))
    }
  }
}

/// A connection that reports which optional control frames it understands.
///
/// The relay accepts this frame from an admitted connection only. The frame is a
/// statement about a client in a room, and a connection that did not send
/// `hello` is in no room. The frame stamps no order, it logs nothing, and it
/// broadcasts nothing. To repeat it is to make the same statement two times.
///
/// A connection that never sends this frame never receives a
/// `CheckpointRequest` frame. At the hard bound, the relay admits a `state`
/// frame only from a client that declared support. See `room_has_capacity`.
/// Such a connection thus also never publishes past that bound.
fn declare_support(
  relay: Relay,
  connection: Int,
  checkpoint_requests: Bool,
) -> Result(#(Relay, List(Action)), Refusal) {
  use #(room, client) <- result.try(
    client_of(relay, connection) |> result.replace_error(NotAdmitted),
  )
  let found = room_of(relay, room)
  let found =
    Room(
      ..found,
      clients: dict.insert(
        found.clients,
        connection,
        Client(..client, supports_checkpoints: checkpoint_requests),
      ),
    )
  Ok(#(store(relay, room, found), []))
}

fn check_publication_slot(
  found: Room,
  connection: Int,
) -> Result(Nil, Refusal) {
  use client <- result.try(
    dict.get(found.clients, connection) |> result.replace_error(NotAdmitted),
  )
  case client.supports_prefix, found.blocked, found.reservation {
    False, _, _ -> Error(CheckpointUnsupported)
    _, True, _ -> Error(CheckpointBlocked)
    True, False, Some(reservation) ->
      case reservation.connection, reservation.state_order {
        None, _ -> Error(CheckpointBlocked)
        Some(owner), 0 if owner == connection -> Ok(Nil)
        _, _ -> Error(CheckpointOccupied)
      }
    True, False, None ->
      Error(Malformed("a publication requires a frozen proof"))
  }
}

fn freeze_checkpoint(
  relay: Relay,
  connection: Int,
  proof: FrozenProof,
) -> Result(#(Relay, List(Action)), Refusal) {
  use #(room, client) <- result.try(
    client_of(relay, connection) |> result.replace_error(NotAdmitted),
  )
  let found = room_of(relay, room)
  use _ <- result.try(check_order_capacity(found))
  use _ <- result.try(case client.supports_prefix {
    True -> Ok(Nil)
    False -> Error(CheckpointUnsupported)
  })
  use _ <- result.try(case found.blocked, found.reservation {
    True, _ -> Error(CheckpointBlocked)
    _, Some(Reservation(connection: None, ..)) -> Error(CheckpointBlocked)
    _, Some(_) -> Error(CheckpointOccupied)
    False, None -> Ok(Nil)
  })
  use _ <- result.try(case list.length(found.log) < max_room_records + 1 {
    True -> Ok(Nil)
    False -> Error(RoomAtCapacity(max_room_records))
  })
  use _ <- result.try(case proof.up_to <= client.delivered {
    True -> Ok(Nil)
    False -> Error(Malformed("frozen watermark exceeds delivered orders"))
  })
  let #(count, bytes) =
    dict.fold(relay.rooms, #(0, 0), fn(acc, _, found) {
      case found.reservation {
        None -> acc
        Some(reservation) -> #(acc.0 + 1, acc.1 + reservation.proof.total_bytes)
      }
    })
  use _ <- result.try(
    case
      count < crdt_state_transfer.max_relay_chunks
      && bytes + proof.total_bytes <= crdt_state_transfer.max_reserved_bytes
    {
      True -> Ok(Nil)
      False -> Error(CheckpointOccupied)
    },
  )
  Ok(
    #(
      store(
        relay,
        room,
        Room(
          ..found,
          reservation: Some(Reservation(
            proof,
            client.from,
            client.session,
            Some(connection),
            0,
            list.filter(client.skipped, fn(order) { order <= proof.up_to }),
            relay.now,
          )),
        ),
      ),
      [],
    ),
  )
}

fn state_payload(raw: String) -> Result(String, Refusal) {
  use envelope <- result.try(
    crdt_wire.decode_envelope(raw, crdt_wire.default_limits())
    |> result.replace_error(Malformed("invalid complete checkpoint state")),
  )
  case envelope.message {
    crdt_wire.State(_) as message ->
      crdt_wire.encode_message(message)
      |> result.map(json.to_string)
      |> result.replace_error(Malformed("invalid checkpoint state payload"))
    _ -> Error(Malformed("checkpoint payload is not a state"))
  }
}

fn publish_candidate(
  relay: Relay,
  connection: Int,
  room: String,
  raw: String,
) -> Result(#(Relay, List(Action)), Refusal) {
  use payload <- result.try(state_payload(raw))
  publish_candidate_payload(relay, connection, room, raw, payload)
}

fn publish_candidate_payload(
  relay: Relay,
  connection: Int,
  room: String,
  raw: String,
  payload: String,
) -> Result(#(Relay, List(Action)), Refusal) {
  let found = room_of(relay, room)
  use reservation <- result.try(option.to_result(
    found.reservation,
    Malformed("missing frozen proof"),
  ))
  use _ <- result.try(
    case
      byte_size(payload) == reservation.proof.total_bytes
      && sha256.hex(payload) == reservation.proof.checksum
    {
      True -> Ok(Nil)
      False ->
        Error(Malformed("state does not match its immutable frozen proof"))
    },
  )
  let order = found.next_order
  let transfer = case byte_size(raw) > max_frame_bytes() {
    True ->
      Some(candidate_transfer(
        room,
        reservation.owner,
        reservation.session,
        raw,
        reservation.proof,
        order,
      ))
    False -> None
  }
  let line =
    record_to_string(CandidateRecord(
      order,
      reservation.owner,
      reservation.session,
      raw,
      reservation.proof,
      reservation.skipped,
    ))
  let found =
    Room(
      ..found,
      next_order: order + 1,
      log: list.append(found.log, [
        Entry(order, reservation.session, raw, True, line, transfer),
      ]),
      reservation: Some(Reservation(..reservation, state_order: order)),
      attested: "",
      clients: answered(found.clients, connection),
    )
  let recipients = others(found, connection)
  Ok(
    #(store(relay, room, delivered(found, [connection, ..recipients], order)), [
      Append(room, line),
      Send(
        connection,
        PrefixResult(
          order,
          reservation.proof.publication_id,
          reservation.proof.epoch,
          order,
          "",
          PublicationReady,
        ),
      ),
      ..list.flat_map(recipients, fn(recipient) {
        deliver_entry(
          found,
          recipient,
          Entry(order, reservation.session, raw, True, line, transfer),
        )
      })
    ]),
  )
}

fn receive_state_chunk(
  relay: Relay,
  connection: Int,
  room: String,
  raw: String,
) -> #(Relay, List(Action), String) {
  let found = room_of(relay, room)
  let assert Some(reservation) = found.reservation
  let assert Ok(envelope) =
    crdt_wire.decode_envelope(raw, crdt_wire.default_limits())
  let assert crdt_wire.StateChunk(chunk) = envelope.message
  let scope =
    crdt_state_transfer.Scope(
      room,
      reservation.owner,
      reservation.session,
      connection,
    )
  let matches =
    chunk.transfer_id == reservation.proof.publication_id
    && chunk.total_bytes == reservation.proof.total_bytes
    && chunk.sha256 == reservation.proof.checksum
  let #(pool, progress) = case matches {
    True ->
      crdt_state_transfer.accept_publication(
        relay.transfers,
        scope,
        chunk,
        relay.now,
        reservation.proof.epoch,
      )
    False -> #(
      crdt_state_transfer.release(relay.transfers, scope),
      Error(p2p.InvalidEnvelope(
        reservation.owner,
        "chunk does not match frozen proof",
      )),
    )
  }
  let relay = Relay(..relay, transfers: pool)
  case progress {
    Ok(crdt_state_transfer.Duplicate) ->
      reject_state_chunk(
        relay,
        room,
        connection,
        "checkpoint publication id was already completed",
      )
    Ok(crdt_state_transfer.Incomplete) -> #(relay, [], "stateChunk")
    Ok(crdt_state_transfer.Complete(payload)) ->
      case
        crdt_wire.decode_state_payload(
          payload,
          reservation.owner,
          crdt_wire.default_limits(),
        )
      {
        Error(_) ->
          reject_state_chunk(relay, room, connection, "invalid complete state")
        Ok(_) -> {
          let raw =
            "{\"v\":1,\"room\":"
            <> json.to_string(json.string(room))
            <> ",\"from\":"
            <> json.to_string(json.string(reservation.owner))
            <> ",\"session\":"
            <> json.to_string(json.string(reservation.session))
            <> ",\"message\":"
            <> payload
            <> "}"
          case
            publish_candidate_payload(relay, connection, room, raw, payload)
          {
            Ok(#(relay, actions)) -> #(relay, actions, "stateChunk")
            Error(_) ->
              reject_state_chunk(
                relay,
                room,
                connection,
                "checkpoint proof mismatch",
              )
          }
        }
      }
    Error(p2p.InvalidEnvelope(_, detail)) ->
      reject_state_chunk(relay, room, connection, detail)
    Error(_) ->
      reject_state_chunk(relay, room, connection, "state transfer rejected")
  }
}

fn reject_state_chunk(
  relay: Relay,
  room: String,
  connection: Int,
  detail: String,
) -> #(Relay, List(Action), String) {
  let found = room_of(relay, room)
  let refusal = Malformed(detail)
  let transfers = case found.reservation {
    Some(reservation) ->
      crdt_state_transfer.release(
        relay.transfers,
        crdt_state_transfer.Scope(
          room,
          reservation.owner,
          reservation.session,
          connection,
        ),
      )
    None -> relay.transfers
  }
  #(
    store(
      Relay(..relay, transfers: transfers),
      room,
      Room(..found, reservation: case found.reservation {
        Some(reservation) if reservation.state_order > 0 ->
          Some(Reservation(..reservation, connection: None))
        _ -> None
      }),
    ),
    refuse(connection, refusal),
    refusal_tag(refusal),
  )
}

fn resolve_checkpoint(
  relay: Relay,
  connection: Int,
  id: String,
  epoch: Int,
) -> Result(#(Relay, List(Action)), Refusal) {
  use #(room, client) <- result.try(
    client_of(relay, connection) |> result.replace_error(NotAdmitted),
  )
  let found = room_of(relay, room)
  use _ <- result.try(check_order_capacity(found))
  use _ <- result.try(case client.supports_prefix {
    True -> Ok(Nil)
    False -> Error(CheckpointUnsupported)
  })
  use _ <- result.try(case found.blocked {
    False -> Ok(Nil)
    True -> Error(CheckpointBlocked)
  })
  use reservation <- result.try(option.to_result(
    found.reservation,
    Malformed("no checkpoint publication"),
  ))
  use _ <- result.try(case reservation.connection {
    None -> Error(CheckpointBlocked)
    Some(owner) if owner == connection -> Ok(Nil)
    _ -> Error(CheckpointOccupied)
  })
  use _ <- result.try(
    case
      reservation.proof.publication_id == id
      && reservation.proof.epoch == epoch
      && reservation.state_order > 0
    {
      True -> Ok(Nil)
      False ->
        Error(Malformed(
          "checkpoint commit does not name the completed candidate",
        ))
    },
  )
  let skipped = set.from_list(list.append(reservation.skipped, client.skipped))
  let kept =
    list.filter(found.log, fn(entry) {
      entry.order == reservation.state_order
      || entry.order > reservation.proof.up_to
      || set.contains(skipped, entry.order)
    })
  let digest = case list.length(kept) == 1 {
    True -> reservation.proof.digest
    False -> ""
  }
  let order = found.next_order
  let marker =
    PrefixRecord(
      order,
      id,
      epoch,
      reservation.state_order,
      digest,
      list.map(kept, fn(entry) { entry.order }),
    )
  let held = set.from_list(list.map(kept, fn(entry) { entry.order }))
  let found =
    Room(
      ..found,
      next_order: order + 1,
      log: kept,
      reservation: None,
      attested: digest,
      attested_order: order,
      checkpoint_order: reservation.state_order,
      prefix_marker: Some(marker),
      resolutions: list.filter([marker, ..found.resolutions], fn(record) {
        case record {
          PrefixRecord(checkpoint: checkpoint, ..) ->
            set.contains(held, checkpoint)
          _ -> False
        }
      }),
      pressure_at: 0,
      clients: dict.map_values(found.clients, fn(_, client) {
        Client(
          ..client,
          skipped: list.filter(client.skipped, fn(order) {
            set.contains(held, order)
          }),
        )
      }),
    )
  Ok(
    #(store(relay, room, delivered(found, [connection], order)), [
      Append(room, record_to_string(marker)),
      Compact(room, compaction_lines(found)),
      Send(
        connection,
        PrefixResult(
          order,
          id,
          epoch,
          reservation.state_order,
          digest,
          PrefixResolved,
        ),
      ),
    ]),
  )
}

/// One order that this connection could not process.
///
/// The relay accepts the claim only when it sent that order to *this*
/// connection. A claim about any other order is a claim about an entry that
/// this client has no evidence of, and to act on it would let a client decide
/// the fate of something that it never saw.
///
/// The relay drops a claim that it does not accept, and that claim is not
/// fatal. A relay that stamps an order that it does not account for is at
/// fault, and the client that speaks to it is not. There is also nothing in the
/// log for such a claim to attach to.
///
/// A skip is a fact about a delivery, and never about the content. The relay
/// does not learn the reason that the client refused the entry, it does not stop
/// to carry that entry to the other clients, and it never deletes that entry on
/// one claim. The claim buys one thing: the next checkpoint of this connection
/// can land *around* the entry, and the compaction carries that entry beside the
/// checkpoint. Without the claim, that entry would block the checkpoint without
/// an end.
///
/// A claim that the relay does not accept changes nothing at all. The relay does
/// not accept a claim for an order that it never delivered, for an order outside
/// its range, and for an order that the log no longer holds. A repeated skip is
/// the same claim two times, and it also changes nothing.
fn skip(
  relay: Relay,
  connection: Int,
  order: Int,
) -> Result(#(Relay, List(Action), Bool), Refusal) {
  use #(room, client) <- result.try(
    client_of(relay, connection) |> result.replace_error(NotAdmitted),
  )
  let found = room_of(relay, room)
  case order >= 1 && order <= client.delivered {
    False -> Ok(#(relay, [], False))
    True -> {
      let claimed = case list.contains(client.skipped, order) {
        True -> client.skipped
        False -> [order, ..client.skipped]
      }
      // Pruned to what the log still holds, so a room that checkpoints
      // regularly never carries claims for entries that are already
      // gone — and a claim about an order that was stamped but never
      // logged, a `hello` or a `digest`, has nothing to attach to at all.
      //
      // Membership is a set rather than a scan: a room being flooded runs
      // this for every refusal, against a lane holding hundreds of
      // records, and a client attaching to one waits for all of it.
      let live = log_orders(found)
      let skipped =
        list.filter(claimed, fn(skipped) { set.contains(live, skipped) })
      case list.length(skipped) > max_client_skips {
        True -> Error(TooManySkips(max_client_skips))
        False -> {
          let relay =
            store(
              relay,
              room,
              Room(
                ..found,
                clients: dict.insert(
                  found.clients,
                  connection,
                  Client(..client, skipped: skipped),
                ),
              ),
            )
          Ok(#(relay, [], True))
        }
      }
    }
  }
}

/// Every line that the log file of a room must hold now: its live entries, in
/// order, with the checkpoint marker of that room, if the room has one. A
/// compaction that dropped that marker would make a restart forget the digest
/// that a client attested, and it would also forget *which* `state` record of
/// the log the room rebuilds from.
///
/// The marker carries `attested`, and that value is `""` after anything arrives
/// after the checkpoint. That is the correct reading: the entry is still the
/// canonical state of the room, and the digest no longer describes the room.
fn compaction_lines(found: Room) -> List(String) {
  let lines = list.map(found.log, fn(entry) { entry.line })
  case found.prefix_marker {
    Some(_) -> list.append(lines, list.map(found.resolutions, record_to_string))
    None -> legacy_compaction_lines(found, lines)
  }
}

fn legacy_compaction_lines(found: Room, lines: List(String)) -> List(String) {
  case found.checkpoint_order > 0 || found.attested != "" {
    False -> lines
    True ->
      list.append(lines, [
        record_to_string(DigestRecord(
          // A room recovered from a log written before markers named
          // their entry has no marker order of its own; the entry it
          // names is a real, already-stamped order, so the rewrite can
          // never collide with one this room is yet to use.
          int.max(found.attested_order, found.checkpoint_order),
          found.attested,
          found.checkpoint_order,
        )),
      ])
  }
}

fn refuse(connection: Int, refusal: Refusal) -> List(Action) {
  let #(reason, detail) = refusal_parts(refusal)
  [Send(connection, Refused(reason, detail)), Close(connection, reason)]
}

/// Admission, with its one continuing obligation.
///
/// The first frame must be a `hello` frame, and that frame fixes the room, the
/// sender, and the session for the whole life of the connection. The relay
/// checks every later frame against those three values. A client thus cannot
/// change its room, it cannot forge the identity of another replica, and it
/// cannot use a session that is already attached. One connection has one
/// replica and one room.
fn admit(
  relay: Relay,
  connection: Int,
  room: String,
  from: String,
  session: String,
  message: MessageKind,
) -> Result(Relay, Refusal) {
  case dict.get(relay.connections, connection), message {
    Ok(admitted_room), _ -> {
      // `admit` and `disconnect` write the connection record and the client
      // record together, so a missing client record means a broken relay. The
      // frame is refused instead of a panic.
      use client <- result.try(
        dict.get(room_of(relay, admitted_room).clients, connection)
        |> result.replace_error(IdentityChanged(
          "the admitted connection has no client record",
        )),
      )
      case
        admitted_room == room,
        client.from == from,
        client.session == session
      {
        True, True, True -> Ok(relay)
        False, _, _ ->
          Error(IdentityChanged(
            "admitted to " <> admitted_room <> ", sent a frame for " <> room,
          ))
        _, False, _ ->
          Error(IdentityChanged(
            "admitted as " <> client.from <> ", sent a frame from " <> from,
          ))
        _, _, False ->
          Error(IdentityChanged(
            "admitted with session "
            <> client.session
            <> ", sent a frame for "
            <> session,
          ))
      }
    }
    Error(Nil), HelloMessage -> {
      let found = case dict.get(relay.rooms, room) {
        Ok(found) -> found
        Error(Nil) -> new_room()
      }
      let taken =
        dict.values(found.clients)
        |> list.any(fn(client) { client.session == session })
      case taken, dict.size(found.clients) >= max_room_clients {
        True, _ -> Error(DuplicateSession(session))
        _, True -> Error(RoomFull(max_room_clients))
        False, False -> {
          let client =
            Client(
              from: from,
              session: session,
              delivered: 0,
              skipped: [],
              supports_checkpoints: False,
              checkpoint_requested: False,
              supports_chunks: False,
              supports_prefix: False,
            )
          Ok(
            Relay(
              ..relay,
              rooms: dict.insert(
                relay.rooms,
                room,
                Room(
                  ..found,
                  clients: dict.insert(found.clients, connection, client),
                ),
              ),
              connections: dict.insert(relay.connections, connection, room),
            ),
          )
        }
      }
    }
    Error(Nil), _ -> Error(NotAdmitted)
  }
}

/// One admitted document frame.
///
/// The relay answers a `stateRequest` frame from its log, and it does not
/// forward that frame. The relay is the one participant that always has the
/// state of the room, and to ask a client for that state would make every
/// attachment a storm of broadcasts.
///
/// The relay stamps every other frame, it logs the frame when that frame is
/// durable, and it sends the frame to the other clients in the room. It never
/// sends the frame back to its sender, because that sender already has it.
///
/// The relay bounds a durable frame **before** it appends that frame. The live
/// log of a room stops at `max_room_records`, whether or not a client reported
/// that it cannot read those records. The half of a flood that no client
/// refused is still a flood. An admitted client that is alone in a room can
/// write correct traffic that no client will skip, and the carriage count,
/// which counts refused records only, would never see it.
///
/// After the log passes `checkpoint_pressure_records`, the relay asks the
/// compatible clients to checkpoint. At the bound, the relay refuses the sender
/// and closes it, and every record that is already on disk stays exactly as it
/// is.
fn route(
  relay: Relay,
  connection: Int,
  room: String,
  session: String,
  message: MessageKind,
  raw: String,
) -> #(Relay, List(Action)) {
  let found = room_of(relay, room)
  case message {
    StateRequestMessage -> {
      let high = found.next_order - 1
      #(
        store(relay, room, delivered(found, [connection], high)),
        list.append(
          list.flat_map(found.log, fn(entry) {
            deliver_entry(found, connection, entry)
          }),
          [Send(connection, Synced(high))],
        ),
      )
    }
    HelloMessage | DigestMessage -> {
      let order = found.next_order
      let found = Room(..found, next_order: order + 1)
      let recipients = others(found, connection)
      #(
        store(relay, room, delivered(found, recipients, order)),
        fan_out(recipients, order, raw),
      )
    }
    ChannelMessage | DeltaMessage -> {
      let order = found.next_order
      let line = record_to_string(TrafficRecord(order, session, raw))
      let found =
        Room(
          ..found,
          next_order: order + 1,
          log: list.append(found.log, [
            Entry(
              order: order,
              session: session,
              envelope: raw,
              state: False,
              line: line,
              transfer: None,
            ),
          ]),
          // A checkpoint stops describing the room the moment
          // anything lands after it, so the attestation goes with it.
          attested: "",
        )
      let recipients = others(found, connection)
      let receipt = case dict.get(found.clients, connection) {
        Ok(client) if client.supports_prefix -> [
          Send(connection, Accepted(order)),
        ]
        _ -> []
      }
      let sent = case receipt {
        [] -> recipients
        _ -> [connection, ..recipients]
      }
      let #(found, asked) = ask_for_checkpoints(found)
      #(store(relay, room, delivered(found, sent, order)), [
        Append(room, line),
        ..list.append(
          receipt,
          list.append(fan_out(recipients, order, raw), asked),
        )
      ])
    }
    StateMessage ->
      case publish_candidate(relay, connection, room, raw) {
        Ok(outcome) -> outcome
        Error(refusal) -> #(relay, refuse(connection, refusal))
      }
    StateChunkMessage -> {
      let #(relay, actions, _) =
        receive_state_chunk(relay, connection, room, raw)
      #(relay, actions)
    }
  }
}

/// The separate publication reservation does not extend the traffic limit.
fn room_has_capacity(found: Room) -> Bool {
  list.length(found.log) < max_room_records
}

/// This connection answered the request that the relay sent to it.
fn answered(clients: Dict(Int, Client), connection: Int) -> Dict(Int, Client) {
  case dict.get(clients, connection) {
    Error(Nil) -> clients
    Ok(client) ->
      dict.insert(
        clients,
        connection,
        Client(..client, checkpoint_requested: False),
      )
  }
}

/// Send a `CheckpointRequest` frame to one connection, if that connection is a
/// candidate for one. A candidate declared checkpoint-request and prefix
/// support, and it has no request outstanding. The function does nothing for every other
/// connection, which is a connection that never declared support, and a
/// connection that still owes an answer.
///
/// The function moves `pressure_at` to the size that it quoted. The next record
/// thus does not evaluate a room that just asked.
fn send_checkpoint_request(
  found: Room,
  size: Int,
  connection: Int,
) -> #(Room, List(Action)) {
  case dict.get(found.clients, connection) {
    Ok(client)
      if client.supports_checkpoints
      && client.supports_prefix
      && !client.checkpoint_requested
    -> #(
      Room(
        ..found,
        clients: dict.insert(
          found.clients,
          connection,
          Client(..client, checkpoint_requested: True),
        ),
        pressure_at: int.max(found.pressure_at, size),
        requests: found.requests + 1,
      ),
      [Send(connection, CheckpointRequest)],
    )
    Ok(_) -> #(found, [])
    Error(Nil) -> #(found, [])
  }
}

/// Ask the attached clients to checkpoint, if the room needs a checkpoint and
/// did not just ask for one.
///
/// The function is bounded and idempotent, and both properties are deliberate:
///
///   * The function asks nothing below `checkpoint_pressure_records`, so an
///     ordinary room never receives one of these frames.
///   * The function does not ask a connection that has a request with no
///     answer, so a client that answers slowly does not receive many requests.
///   * A room that asked does not ask again until its log grows another
///     `checkpoint_request_interval`. The hard bound of a flood thus also
///     bounds the frames that the flood can produce.
///   * The function asks a connection that declared
///     checkpoint-request and prefix support. A client that a developer built
///     against an earlier version of this lane thus never receives a frame that
///     it would treat as a violation.
///
/// The request carries no body, order, or digest. A client answers from its own
/// merged state, so there is no path from the diagnostic sequence of a relay
/// into a document through this frame.
///
/// An append drives this function, in a room whose log still grows toward the
/// bound. A room that is already *at* the bound cannot grow, and this function
/// never asks it. The ordinary attach flow can reserve one strict checkpoint
/// publication at the bound. An occupied or blocked reservation still refuses
/// another publication. See `room_has_capacity`.
fn ask_for_checkpoints(found: Room) -> #(Room, List(Action)) {
  let size = list.length(found.log)
  case
    size >= checkpoint_pressure_records
    && size >= found.pressure_at + checkpoint_request_interval
  {
    False -> #(found, [])
    True -> {
      let targets =
        dict.to_list(found.clients)
        |> list.filter(fn(entry) {
          { entry.1 }.supports_checkpoints
          && { entry.1 }.supports_prefix
          && !{ entry.1 }.checkpoint_requested
        })
        |> list.map(fn(entry) { entry.0 })
        |> list.sort(int.compare)
      // The mark advances even when nobody is a candidate, so a room that
      // has asked does not re-evaluate its clients on every one of the
      // next `checkpoint_request_interval` records.
      list.fold(
        targets,
        #(Room(..found, pressure_at: size), []),
        fn(carried, connection) {
          let #(found, actions) = carried
          let #(found, more) = send_checkpoint_request(found, size, connection)
          #(found, list.append(actions, more))
        },
      )
    }
  }
}

/// An attestation: the digest of the publisher, with the highest order that the
/// publisher accounted for when it published.
///
/// The relay cannot check any of that, and it does not claim to. This is the
/// **attestation of a trusted client**, which some component authenticated
/// before it admitted that client. Admission is the trust boundary that this
/// design rests on. The relay applies every rule that it *can* apply. It clamps
/// `upTo` to the orders that it sent to this connection, and the checkpoint of a
/// publisher never retires a record that the same publisher reported as
/// skipped.
///
/// There are three kinds of entry, and the relay removes one kind only:
///
///   * **subsumed**: an entry at the clamped `upTo` or below it, or an entry
///     that the publisher wrote. The published state *claims to contain* that
///     entry, so the relay retires it.
///   * **skipped**: an entry that *this* connection reported as unreadable. The
///     published state says that it does *not* contain that entry, so the relay
///     **keeps** it, beside the checkpoint, on disk and in memory.
///   * **outstanding**: every other entry, for example a concurrent state or a
///     delta that raced the publication. The client did not account for that
///     entry, so the echo is empty and the log does not change.
///
/// A checkpoint thus never makes the history of the room shorter. It replaces
/// the entries that the publisher merged with that merge, and it carries every
/// entry that the publisher did not merge forward, without a change. A later
/// client that *can* read those entries still receives them, and the checkpoint
/// of that client, which has no skip to keep them alive, finally retires
/// them.
fn others(room: Room, sender: Int) -> List(Int) {
  dict.keys(room.clients)
  |> list.sort(int.compare)
  |> list.filter(fn(connection) { connection != sender })
}

fn candidate_transfer(
  room: String,
  owner: String,
  session: String,
  envelope: String,
  proof: FrozenProof,
  order: Int,
) -> Result(crdt_state_transfer.Outgoing, Refusal) {
  use payload <- result.try(
    proven_candidate_payload(envelope, room, owner, session, proof)
    |> result.replace_error(Malformed(
      "stored state does not match its proven payload",
    )),
  )
  let id =
    sha256.hex(
      json.to_string(
        json.array(
          [
            json.string(room),
            json.string(owner),
            json.string(session),
            json.int(order),
            json.string(proof.checksum),
          ],
          fn(value) { value },
        ),
      ),
    )
  crdt_state_transfer.outgoing(
    room,
    owner,
    session,
    payload,
    id,
    proof.checksum,
  )
  |> result.replace_error(Malformed("stored state exceeds transfer limits"))
}

fn deliver_entry(room: Room, connection: Int, entry: Entry) -> List(Action) {
  case entry.transfer {
    None ->
      case byte_size(entry.envelope) <= max_frame_bytes() {
        True -> [Send(connection, Frame(entry.order, entry.envelope))]
        False -> refuse(connection, Malformed("stored state cannot be framed"))
      }
    Some(Error(reason)) -> refuse(connection, reason)
    Some(Ok(source)) ->
      case dict.get(room.clients, connection) {
        Ok(client) if client.supports_chunks -> [
          SendState(connection, entry.order, source),
        ]
        _ -> refuse(connection, CheckpointUnsupported)
      }
  }
}

fn fan_out(recipients: List(Int), order: Int, raw: String) -> List(Action) {
  list.map(recipients, fn(connection) { Send(connection, Frame(order, raw)) })
}

/// Record that the relay sent everything up to `order` to these connections.
fn delivered(room: Room, recipients: List(Int), order: Int) -> Room {
  Room(
    ..room,
    clients: list.fold(recipients, room.clients, fn(clients, connection) {
      case dict.get(clients, connection) {
        Error(Nil) -> clients
        Ok(client) ->
          dict.insert(
            clients,
            connection,
            Client(..client, delivered: int.max(client.delivered, order)),
          )
      }
    }),
  )
}

fn room_of(relay: Relay, room: String) -> Room {
  case dict.get(relay.rooms, room) {
    Ok(found) -> found
    Error(Nil) -> new_room()
  }
}

fn store(relay: Relay, room: String, found: Room) -> Relay {
  Relay(..relay, rooms: dict.insert(relay.rooms, room, found))
}

// ─────────────────────────────────────────────────────────────────────────────
// Replay
// ─────────────────────────────────────────────────────────────────────────────

/// Rebuild one room from its durable lines.
///
/// This function skips a line that it cannot read, and such a line is not
/// fatal. The caller gives this module a list of lines, and the module cannot
/// separate an incomplete tail from a corrupt middle. That decision belongs to
/// the component that read the file. The reference service makes that decision
/// before it calls this function: it removes an incomplete trailing fragment and
/// refuses to start, or it quarantines the file, for every other fault. What
/// arrives here is thus already the log that the service intends to replay.
///
/// Three properties of a room that is *already* in memory never move backwards
/// when this function reads the lines:
///
///   * `next_order` only moves forward, to `max(existing, highest + 1)`. To
///     reuse an order that the relay already delivered to a live connection
///     would make the `delivered` clamp of that connection useless, and it
///     would let a later attestation retire an entry that no client saw.
///   * The function takes the **attestation** of the room from the disk only
///     when the disk proves a *current* one, which is a checkpoint marker that
///     is the newest record in the file. A record that the relay logged after a
///     checkpoint means that the checkpoint no longer describes the room.
///   * The function also takes the **canonical checkpoint entry** of the room,
///     which the marker names in its `c` field. A restart thus cannot leave the
///     room unable to say which of its `state` records is canonical. For a log
///     that a relay wrote before a marker named its entry, the function uses
///     the newest `state` record in that log.
pub fn replay(relay: Relay, room: String, lines: List(String)) -> Relay {
  let read =
    list.filter_map(lines, fn(line) {
      string_to_record(line) |> result.map(fn(record) { #(line, record) })
    })
  let relay = case
    list.any(read, fn(pair) {
      case pair.1 {
        CandidateRecord(..) | PrefixRecord(..) -> True
        _ -> False
      }
    })
  {
    True -> replay_prefix(relay, room, read)
    False -> legacy_replay(relay, room, lines)
  }
  let #(invalid, highest) =
    list.fold(lines, #(False, 0), fn(acc, line) {
      case byte_size(line) <= max_record_bytes() {
        False -> #(True, max_safe_order)
        True ->
          case json.parse(line, record_decoder()) {
            Ok(RawRecord(at, "candidate", ..))
            | Ok(RawRecord(at, "prefix", ..)) ->
              case string_to_record(line) {
                Ok(_) -> acc
                Error(_) -> #(
                  True,
                  int.max(acc.1, case safe_order(at) {
                    True -> at
                    False -> max_safe_order
                  }),
                )
              }
            _ -> acc
          }
      }
    })
  case invalid {
    False -> relay
    True -> {
      let found = room_of(relay, room)
      store(
        relay,
        room,
        Room(
          ..found,
          blocked: True,
          next_order: int.max(found.next_order, highest + 1),
        ),
      )
    }
  }
}

fn replay_prefix(
  relay: Relay,
  room: String,
  read: List(#(String, LogRecord)),
) -> Relay {
  let ordered =
    list.sort(read, fn(left, right) {
      int.compare(record_order(left.1), record_order(right.1))
    })
  let entries =
    list.filter_map(ordered, fn(pair) {
      case pair.1 {
        CandidateRecord(order, owner, session, envelope, proof, _) ->
          Ok(
            Entry(
              order,
              session,
              envelope,
              True,
              pair.0,
              case byte_size(envelope) > max_frame_bytes() {
                True ->
                  Some(candidate_transfer(
                    room,
                    owner,
                    session,
                    envelope,
                    proof,
                    order,
                  ))
                False -> None
              },
            ),
          )
        StateRecord(order, session, envelope) ->
          Ok(Entry(order, session, envelope, True, pair.0, None))
        TrafficRecord(order, session, envelope) ->
          Ok(Entry(order, session, envelope, False, pair.0, None))
        _ -> Error(Nil)
      }
    })
  let #(log, resolved, marker, resolutions) =
    list.fold(ordered, #(entries, set.new(), None, []), fn(acc, pair) {
      case pair.1 {
        PrefixRecord(order, id, epoch, checkpoint, digest, retained) as marker ->
          case
            list.find(ordered, fn(candidate) {
              case candidate.1 {
                CandidateRecord(at, _, _, _, proof, _) ->
                  at == checkpoint
                  && proof.publication_id == id
                  && proof.epoch == epoch
                _ -> False
              }
            })
          {
            Error(_) -> acc
            Ok(#(_, CandidateRecord(_, _, _, _, proof, skipped))) -> {
              let kept = set.from_list(retained)
              let safe =
                list.all(acc.0, fn(entry) {
                  entry.order >= order
                  || {
                    entry.order <= proof.up_to
                    && !list.contains(skipped, entry.order)
                  }
                  || set.contains(kept, entry.order)
                })
              let next =
                list.filter(acc.0, fn(entry) {
                  entry.order > order || set.contains(kept, entry.order)
                })
              let at_resolution =
                list.filter(next, fn(entry) { entry.order < order })
              case
                safe
                && {
                  digest == ""
                  || {
                    digest == proof.digest && list.length(at_resolution) == 1
                  }
                }
              {
                True -> #(next, set.insert(acc.1, checkpoint), Some(marker), [
                  marker,
                  ..acc.3
                ])
                False -> acc
              }
            }
            _ -> acc
          }
        _ -> acc
      }
    })
  let highest =
    list.fold(ordered, 0, fn(high, pair) { int.max(high, record_order(pair.1)) })
  let #(checkpoint, digest, marker_order) = case marker {
    Some(PrefixRecord(order, _, _, checkpoint, digest, _)) -> #(
      checkpoint,
      case order == highest && list.length(log) == 1 {
        True -> digest
        False -> ""
      },
      order,
    )
    _ -> #(0, "", 0)
  }
  let unresolved =
    list.filter_map(ordered, fn(pair) {
      case pair.1 {
        CandidateRecord(order, owner, session, _, proof, skipped) ->
          case set.contains(resolved, order) {
            True -> Error(Nil)
            False ->
              Ok(Reservation(proof, owner, session, None, order, skipped, 0))
          }
        _ -> Error(Nil)
      }
    })
  let reservation = case list.first(unresolved) {
    Ok(value) -> Some(value)
    Error(_) -> None
  }
  let legacy_unproven =
    list.any(ordered, fn(pair) {
      case pair.1 {
        StateRecord(..) -> True
        _ -> False
      }
    })
  let existing = room_of(relay, room)
  store(
    relay,
    room,
    Room(
      ..existing,
      next_order: int.max(existing.next_order, highest + 1),
      log: log,
      reservation: reservation,
      blocked: legacy_unproven || list.length(unresolved) > 1,
      attested: digest,
      attested_order: marker_order,
      checkpoint_order: checkpoint,
      prefix_marker: marker,
      resolutions: list.filter(resolutions, fn(record) {
        case record {
          PrefixRecord(checkpoint: checkpoint, ..) ->
            list.any(log, fn(entry) { entry.order == checkpoint })
          _ -> False
        }
      }),
      pressure_at: 0,
    ),
  )
}

fn legacy_replay(relay: Relay, room: String, lines: List(String)) -> Relay {
  // The line is kept beside the record it parsed to, so a record that
  // is later carried into a compaction leaves as the bytes this file
  // held rather than as a re-encoding of them.
  let read =
    list.filter_map(lines, fn(line) {
      string_to_record(line) |> result.map(fn(record) { #(line, record) })
    })
  let records = list.map(read, fn(pair) { pair.1 })
  let log =
    list.filter_map(read, fn(pair) {
      let #(line, record) = pair
      case record {
        StateRecord(order, session, envelope) ->
          Ok(Entry(
            order: order,
            session: session,
            envelope: envelope,
            state: True,
            line: line,
            transfer: None,
          ))
        TrafficRecord(order, session, envelope) ->
          Ok(Entry(
            order: order,
            session: session,
            envelope: envelope,
            state: False,
            line: line,
            transfer: None,
          ))
        DigestRecord(_, _, _) -> Error(Nil)
        _ -> Error(Nil)
      }
    })
  let highest =
    list.fold(records, 0, fn(carried, record) {
      int.max(carried, record_order(record))
    })
  // The newest marker the file holds, whether or not it is still current.
  let marker =
    list.fold(records, None, fn(carried, record) {
      case record, carried {
        DigestRecord(order, _, _), Some(DigestRecord(held, _, _))
          if order <= held
        -> carried
        DigestRecord(_, _, _), _ -> Some(record)
        StateRecord(_, _, _), _ -> carried
        TrafficRecord(_, _, _), _ -> carried
        _, _ -> carried
      }
    })
  let #(attested, attested_order, marked) = case marker {
    Some(DigestRecord(order, digest, checkpoint)) if order == highest -> #(
      digest,
      order,
      checkpoint,
    )
    // A marker with anything logged after it: the digest has stopped
    // describing the room, and the entry it names is still the room's
    // canonical state.
    Some(DigestRecord(order, _, checkpoint)) -> #("", order, checkpoint)
    None -> #("", 0, 0)
    Some(StateRecord(_, _, _)) -> #("", 0, 0)
    Some(TrafficRecord(_, _, _)) -> #("", 0, 0)
    _ -> #("", 0, 0)
  }
  let checkpoint_order = case
    marked > 0 && list.any(log, fn(entry) { entry.order == marked })
  {
    True -> marked
    // Either an older log, whose markers did not name their entry, or a
    // marker naming a record that is no longer here. The newest `state`
    // in the log is the room's best canonical answer, and pinning one
    // entry is cheap; pinning none risks a room losing the state a fresh
    // attachment rebuilds from.
    False ->
      log
      |> list.filter(fn(entry) { entry.state })
      |> list.fold(0, fn(carried, entry) { int.max(carried, entry.order) })
  }
  let existing = room_of(relay, room)
  store(
    relay,
    room,
    Room(
      ..existing,
      next_order: int.max(existing.next_order, highest + 1),
      log: log,
      attested: attested,
      attested_order: attested_order,
      checkpoint_order: checkpoint_order,
      reservation: None,
      blocked: list.any(log, fn(entry) { entry.state && entry.order != marked }),
      prefix_marker: None,
      resolutions: [],
      // A recovered room has asked nobody for anything yet, and a log
      // read back above the pressure mark should ask the first client
      // that attaches rather than waiting for growth it may never see.
      pressure_at: 0,
    ),
  )
}

fn record_order(record: LogRecord) -> Int {
  case record {
    StateRecord(order, _, _) -> order
    TrafficRecord(order, _, _) -> order
    DigestRecord(order, _, _) -> order
    CandidateRecord(order, ..) -> order
    PrefixRecord(order, ..) -> order
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// The service seam
// ─────────────────────────────────────────────────────────────────────────────

/// The socket actions as `#(connection, payload, close_reason)` triples. A
/// `Send` action carries its encoded frame and an empty close reason. A `Close`
/// action carries an empty payload and its reason. The function keeps the order,
/// so the `error` frame of a refusal always goes out before its close.
pub fn render_sockets(actions: List(Action)) -> List(#(Int, String, String)) {
  list.filter_map(actions, fn(action) {
    case action {
      Send(connection, frame) -> Ok(#(connection, server_to_string(frame), ""))
      SendState(..) -> panic as "State streams require render_egress"
      Close(connection, reason) -> Ok(#(connection, "", reason))
      Append(_, _) -> Error(Nil)
      Compact(_, _) -> Error(Nil)
    }
  })
}

pub type Egress {
  EgressFrame(connection: Int, payload: String)
  EgressState(connection: Int, order: Int, source: crdt_state_transfer.Outgoing)
  EgressClose(connection: Int, reason: String)
}

pub fn render_egress(actions: List(Action)) -> List(Egress) {
  list.filter_map(actions, fn(action) {
    case action {
      Send(connection, frame) ->
        Ok(EgressFrame(connection, server_to_string(frame)))
      SendState(connection, order, source) ->
        Ok(EgressState(connection, order, source))
      Close(connection, reason) -> Ok(EgressClose(connection, reason))
      Append(..) | Compact(..) -> Error(Nil)
    }
  })
}

pub fn stream_frame(
  source: crdt_state_transfer.PreparedOutgoing,
  order: Int,
  index: Int,
) -> Result(String, String) {
  crdt_state_transfer.outgoing_envelope(source, index)
  |> result.map(fn(envelope) { server_to_string(Frame(order, envelope)) })
  |> result.replace_error("state stream could not render its chunk")
}

/// The storage actions as `#(room, mode, lines)` triples, where `mode` is
/// `append` or `compact`.
///
/// The function keeps the order, and that order is the guarantee. The append
/// that carries a checkpoint always comes before the compaction that keeps that
/// checkpoint. A service that performs these actions in order, and durably,
/// thus cannot lose a record to a crash between two of them.
pub fn render_storage(
  actions: List(Action),
) -> List(#(String, String, List(String))) {
  list.filter_map(actions, fn(action) {
    case action {
      Append(room, line) -> Ok(#(room, "append", [line]))
      Compact(room, lines) -> Ok(#(room, "compact", lines))
      Send(_, _) -> Error(Nil)
      SendState(..) -> Error(Nil)
      Close(_, _) -> Error(Nil)
    }
  })
}
