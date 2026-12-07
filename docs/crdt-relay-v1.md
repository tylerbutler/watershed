# `crdt_relay_v1` — the optional sequencer relay lane

This is the contract a sequencer must implement for Watershed's peer-to-peer
CRDT documents to use it as a durable delta path. The **normative
specification is the module docstring of `src/watershed/crdt_relay.gleam`**,
the pure protocol module both sides share; the tests in
`test/watershed/crdt_relay_test.gleam` are its executable form. This page is
the wire-format reference and the operator's guide. The client half ships in
this repository (`src/watershed/crdt_sequencer_js.gleam`) and the server half
does not: **Floodgate is an external repository and nothing in this one
modifies it.** `tools/relay/server.mjs` is a reference service that
implements the contract end to end.

A relay is optional. A p2p document works with no sequencer at all, `Auto`
never waits for one to become ready, and `P2pOnly` never opens a socket to
one.

This lane is the **cross-device durability boundary**. `watershed/persist_js`
and `watershed_lustre/crdt.open` make one browser profile durable offline with
IndexedDB snapshots, but those bytes stay local and storage/import failures are
surfaced to the app rather than hidden. A fresh browser, a second device, or a
room after the last peer closed can recover only from another live peer or from
this relay's durable log. Signaling alone is never storage.

## What a relay is, and is not

A relay is a **durable fan-out point**. It stamps a diagnostic order, keeps a
log it can replay, broadcasts what it accepts, and answers a `stateRequest`
from what it holds. It never merges, never decides which of two replicas is
right, and never applies a kernel operation. Ordinary channel and delta bodies
stay opaque. A checkpoint requires complete framing, checksum, State type and
payload-bound validation; it still leaves with the publisher's bytes. The order it
stamps is diagnostic: it lives outside the envelope and no client passes it
to a kernel, a message id, a digest, or an event.

It is also **not the legacy sequenced DDS lane**. This is a separate endpoint
or subprotocol with its own capability negotiation; CRDT envelopes are never
tunnelled through the Fluid document lane.

## The lane

One WebSocket per document. Text frames only. Client-to-relay frames and decoded
inner envelopes have a 262,144-byte limit. Relay-to-client JSON wrappers have
a separate conservative limit of `6 * 262144 + 55 = 1572919` bytes: escaping
one inner byte can require six outer bytes. The client checks the wrapper
before parsing, then checks the decoded inner envelope against its own limit.
An ordinary small State remains an ordinary envelope even when its escaped
wrapper exceeds 262,144 bytes.

### The greeting

The relay speaks first, before the client has said anything:

```json
{
  "type": "connected",
  "capabilities": {
    "crdt_relay_v1": true,
    "state_chunks_v1": true,
    "checkpoint_prefix_v1": true
  },
  "limits": { "envelopeBytes": 262144 }
}
```

A client that does not see `crdt_relay_v1` set to `true` treats the endpoint
as a sequencer without this lane. Under `Auto` it is a reported status and the document carries on
over WebRTC; under `SequencedOnly` it is a readiness failure. Anything other
than the greeting, before the greeting, is a handshake violation: the client
reports it and drops the socket.

Large-State transfer requires `state_chunks_v1`. Checkpoint publication requires
`checkpoint_prefix_v1`, including small checkpoints. Publishers and relay
implementations need a coordinated upgrade; ordinary nonpublishing traffic
keeps its existing behavior. Missing support produces an explicit unsupported
status, not an incompatible transfer or a legacy-attestation fallback.

### Client → relay

**Encoded `crdt_wire.Envelope` strings, unchanged** — exactly the strings a
WebRTC data channel would carry:

| type | what the relay does |
| --- | --- |
| `hello` | admits the connection, then broadcasts |
| `channel` | logs, then broadcasts |
| `delta` | logs, then broadcasts |
| `stateRequest` | answers from its own log; does **not** broadcast |
| `state` | logs, then broadcasts |
| `stateChunk` | assembles a negotiated checkpoint; logs and broadcasts only the complete State |
| `digest` | broadcasts; not durable content |

`error` is not on the list: a relay is not a peer and has nobody to be
rejected by, so an `error` envelope is refused as `unsupportedMessage`.

**Control frames:**

```json
{ "type": "attest", "digest": "<the client's own digest>", "upTo": 12 }
{ "type": "skip", "order": 7 }
{ "type": "supports", "checkpointRequests": true, "state_chunks_v1": true, "checkpoint_prefix_v1": true }
{ "type": "checkpointProof", "publicationId": "<session-scoped id>", "epoch": 1, "digest": "<frozen state digest>", "upTo": 12, "totalBytes": 300000, "sha256": "<SHA-256 of State payload bytes>" }
{ "type": "checkpointCommit", "publicationId": "<same id>", "epoch": 1 }
```

- `checkpointProof` freezes the candidate's identity, epoch, payload length,
  checksum, digest and accounted publication watermark before sending State.
  Later receipts cannot raise that watermark.
- `checkpointCommit` requests resolution of that exact durable candidate.
  It does not supply a new digest or watermark.
- `attest` remains a recognized legacy control, but cannot authorize a new
  publication without the strict negotiated proof protocol.
- `skip` names the exact order of a relayed entry this client could not
  merge, the moment it refuses one.
- `supports` opts in to being *asked* for a checkpoint, sent once after the
  admitting `hello`. A relay never sends `checkpointRequest` to a connection
  that has not said this, so a client written against an earlier version of
  this lane is never sent a frame it would treat as a violation. It also
  advertises chunk and prefix support. Checkpoint requests require prefix
  support; checkpoint admission uses one bounded reservation per room.

### Relay → client

```json
{ "type": "frame",    "order": 12, "envelope": "<the sender's exact string>" }
{ "type": "synced",   "order": 12 }
{ "type": "attested", "order": 13, "digest": "<echo, or empty>" }
{ "type": "accepted", "order": 12 }
{ "type": "checkpointPrefixResult", "order": 14, "publicationId": "<id>", "epoch": 1, "checkpoint": 13, "digest": "<candidate digest>", "status": "resolved" }
{ "type": "checkpointRequest" }
{ "type": "error",    "reason": "malformed", "detail": "…" }
```

- `frame` carries one relayed envelope; `order` is outside it.
- Large State uses ordered `stateChunk` envelopes inside `frame` wrappers.
  The chunks share one logical State order; they are not independent edits.
- `synced` ends the burst a `stateRequest` produced.
- `attested` answers an `attest`: the digest echoed back when the relay's
  content is exactly the published state plus what that client reported
  skipped, and `""` otherwise.
- `accepted` gives a prefix-capable sender authoritative order evidence for
  its own durable write, after storage succeeds. It does not echo or remerge
  that write.
- `checkpointPrefixResult` reports `published`, `resolved`, or `blocked` for
  the immutable candidate. Results can advance live order evidence, but
  cannot change a frozen watermark. A resolved prefix with retained tail
  does not prove whole-room convergence.
- `checkpointRequest` asks a prefix-capable client to freeze and publish its
  merged state. It carries **nothing at all**.
- `error` is terminal: the socket is closed after it.

A relay that stamps nothing may send a bare envelope string instead of a
`frame` wrapper; the client accepts that and reports its order as `0`.

## Admission — the trust boundary

**Admission and authentication are this lane's trust boundary**, and in
particular the checkpoint's: a relay never merges, so it takes an admitted
client's word for what its published state contains. The reference service's
rules are bounded examples, not a security model — a deployment substitutes
its own authentication, and defence against a malicious *admitted* client
belongs to that deployment. What must be kept is that admission is decided
from the envelope's *preamble* and never from a payload.

Refusals, each of which writes an `error` frame, closes that connection, and
leaves the room exactly as it was:

| reason | when |
| --- | --- |
| `notAdmitted` | any frame before the admitting `hello` |
| `identityChanged` | a frame naming a different room, sender, or session |
| `duplicateSession` | a session already attached to the room |
| `invalidRoom` | empty, or over 128 UTF-8 bytes |
| `roomFull` | more than 32 clients (reference value) |
| `frameTooLarge` | over the envelope byte limit |
| `malformed` | unparseable, or failing a structural check |
| `unsupportedMessage` | a message type not in the table above |
| `tooManySkips` | more than 1 024 outstanding live skips |
| `roomAtCapacity` | a durable frame that would take the live log past `max_room_records`, checked *before* the append |
| `checkpointUnsupported` | a publisher did not negotiate `checkpoint_prefix_v1` |
| `checkpointOccupied` | the room already has an unresolved publication |
| `checkpointBlocked` | a durable candidate has no live owner; recovery is unsupported |

### Structural checks

A relay first checks the fields that name or address a message. Ordinary
`contents` and `snapshot` bodies stay opaque. The table describes those
initial shape checks; checkpoint publication also requires the complete
State validation below. Shape acceptance alone does not authorize publication.

| type | checked |
| --- | --- |
| `hello` | `compatibility` and `root` are strings |
| `channel` | `descriptor.address` is a valid address, `descriptor.createdBy` is the creator that address names, `descriptor.channelType` is a non-empty string |
| `delta` | `id` is `[replica, counter]` with a valid replica and `counter >= 0`, `address` is a valid address, `channelType` is a non-empty string |
| `state` | `channels` is a list (its elements are never inspected) |
| `digest` | `digest` is a string |
| `stateRequest` | nothing to check |

## Bounded State transfer

The P2P envelope version remains 1; the Fluid DDS wire is unchanged. Upgraded
senders use an ordinary `state` envelope when it fits. Otherwise, after chunk
negotiation, they send `stateChunk` with `transferId`, `index`, `totalChunks`,
`totalBytes`, required `chunkBytes`, `sha256`, and base64 `data`, inside the
existing room/from/session preamble.

Transfer bytes encode one complete State payload. The target chunk width is
16,384 raw bytes, with an absolute maximum of 65,536. A sender reduces the
declared width to fit the actual encoded connection limit; 65,536 raw bytes
alone require 87,384 base64 bytes before metadata. Every nonfinal chunk must
match `chunkBytes`; the final chunk must match the exact remainder. The
receiver checks metadata, identity, indices and totals before reservation.

| Resource | Bound |
| --- | --- |
| Complete State payload | 16,777,216 bytes |
| Decoded channel snapshot | 4,194,304 bytes |
| Incomplete transfers per receiving document | 2; at most 1 per peer/session |
| Reserved payload bytes per document / relay | 33,554,432 |
| Chunk records per transfer / document / relay | 1,024 / 2,048 / 4,096 |
| Incomplete transfer lifetime | 30,000 ms |
| Checkpoint-publication reservations per room | 1 |

Reordered chunks are safe. Identical duplicates are idempotent; inconsistent
duplicates reject the transfer. Missing chunks expire, and disconnect or
generation replacement releases volatile assembly reservations. A complete
durable candidate does not expire or lose its occupied slot.

Completed-transfer fingerprints share the chunk-record budget with active
assemblies. New reservations may trim those volatile fingerprints; the cache
never retains another complete payload or changes a durable candidate.
Cached relay delivery also binds the original logical order. A duplicate
cannot reopen assembly, repeat a typed State callback, clear a newer delivery
barrier, or supply evidence for a different order. Publication fingerprints
bind the frozen epoch, and a receipt still requires the corresponding durable
candidate or prefix marker; a cache miss grants no ownership or proof.

The receiver verifies exact complete length and SHA-256 before bounded State
decoding and one atomic merge. The typed `on_state(Envelope) -> Bool` callback
handles assembled State; ordinary capped-string `on_envelope` stays unchanged.
Callback rejection is observable. A separately recorded explicit `skip` may
account for a fully validated rejected State, including an oversized union;
it cannot claim a successful merge or make the skipped record compactable.
Malformed, incomplete, checksum-invalid or type-invalid State cannot advance
the logical frontier or produce successful `synced` handling.

Local edits and imports must fit the transferable document ceiling before
commit. Remote unions receive the same atomic preflight. If two valid offline
branches exceed the ceiling together, the receiver preserves its accepted
document and export/checkpoint state and reports the typed capacity error.
It does not evict edits or claim convergence.

## Attestation, skips, and the hard bound

The module docstring is normative here; in brief:

- **Attachment**: `hello`, declare support, `stateRequest`, account for replay,
  then freeze proof, publish State and commit that candidate. Ordered chunks
  and receipts cannot leap over an incomplete logical State. A resolved
  prefix with unchanged local published state can restore the durable lane
  as `RelayPrimary("")`; the empty digest does not claim tail convergence.
- **Compaction covers the frozen proven prefix only.** Retain later,
  skipped and unproven records, including the publisher's own postfreeze
  traffic. Publication 771 can cover through 770 while traffic 772 arrives
  before commit: retain candidate 771 and traffic 772, and keep the room
  digest empty. A later receipt for 772 cannot change the frozen 770.
- **A skip is a fact about delivery, not content.** It is honoured only for
  an order this connection was sent that still names a live log entry;
  duplicates, unseen and future orders are ignored. A skipped entry keeps
  being replayed to everyone else, is carried past that client's
  checkpoints, and is retired only by a client that merged it.
- **The live log is bounded** at `max_room_records` (1 024), checked before
  the append. Past `checkpoint_pressure_records` (768) the relay sends
  `checkpointRequest` to supports-declaring clients, re-asking only after
  `checkpoint_request_interval` (64) records of further growth; at the bound
  the sender of the crossing frame is refused with `roomAtCapacity`. One
  strict checkpoint reservation may occupy the publication slot at that
  bound. A completed chunk transfer counts as one publication, not one
  durable record per chunk. An unresolved candidate blocks another
  publication; it is never silently replaced. `max_client_skips` (1 024) ≥ `max_room_records`, so a
  client refusing every record in a full room is never closed for it.

Publisher loss or restart preserves a completed candidate's occupied slot
and reports blocked status. Accepted legacy/unproven State also stays
occupied and blocked. The relay does not infer a new owner or watermark,
migrate old records, hand off a candidate, or expire a completed publication.

## Durability

The reference service keeps one append-only JSONL file per room in a
caller-supplied data directory:

```json
{"o":3,"k":"state","s":"<session>","e":"<envelope>"}
{"o":4,"k":"traffic","s":"<session>","e":"<envelope>"}
{"o":5,"k":"digest","d":"<attested digest>","c":3}
```

The `digest` line is the room's **checkpoint marker**. `d` is the digest a
client attested; `c` names the order of the canonical `state` record — the
one a fresh attachment rebuilds from. `c` is optional for a reader: a log
written without it replays with the newest `state` record as canonical. A
marker's `d` counts only while the marker is the newest record in the file;
a marker rewritten by a later compaction carries `""` while still naming the
entry.

New publications use a `candidate` record with `o`, `from`, `s`, exact
envelope `e`, frozen proof `p`, and `skipped` orders. A `prefix` record holds
`o`, `publicationId`, `epoch`, canonical checkpoint `c`, digest `d`, and
`retained` orders. Replay validates the candidate's immutable payload and
proof; it does not manufacture proof from an old `state` or `digest` record.
A retained tail leaves the current-room digest empty even when the frozen
candidate has resolved.

Rules a durable relay must keep:

- append before acknowledging, changing the service's in-memory relay, or
  writing sockets; storage failure stops output instead of emitting an
  acceptance receipt or continuing from an uncommitted state;
- **compact only after a later canonical state has been durably written**:
  write the replacement beside the log and rename over it, and only after
  the append that carried the checkpoint was flushed;
- **never compact away later, unproven, or skipped records** —
  the replacement holds them in ascending order beside the checkpoint;
- **keep the original resolution marker for each retained resolved candidate
  across every compaction**; replay must distinguish it from an abandoned,
  unresolved candidate even after a newer checkpoint;
- **never rewind a room's order**: on replay, the next order is
  `max(what it had reached, highest order read + 1)`;
- **own the data directory exclusively while writing it** — see below;
- **bound the live log before appending**, asking for a checkpoint first;
- replay every line on start, before the first socket is accepted, removing
  any stale `*.tmp` staging file a crashed compaction left behind;
- **repair a torn trailing line, and only that.** An unreadable line
  anywhere else is a record that was complete when acknowledged: the
  reference refuses to start (`CorruptLogError`) or, under
  `--on-corrupt quarantine`, moves the whole file aside byte for byte and
  starts that room empty.

## One writer per data directory

Two processes writing one directory are two room states, each compacting
from a version the other has already moved past. So a **writing** store
takes an exclusive lock before it reads a single log:

```
relay-data/relay.lock/owner.json
{"pid":4242,"host":"gannet","purpose":"serve","startedAt":"…"}
```

- the lock is a **directory**, created with `mkdir`, which is atomic;
- it is released on an orderly `close()` and on the CLI's signal handlers,
  and by a store that throws while opening;
- a lock left by a crash is recovered **only when its owner is demonstrably
  dead**: same host, and a pid `kill(pid, 0)` reports as gone (`ESRCH`) —
  removed, and the acquisition retried once;
- **an ambiguous lock is never taken.** A live pid, `EPERM`, another host, a
  missing or unreadable owner file — all refuse, naming the owner where
  there is one. A refused acquisition writes nothing at all.

## The operator workflow

```
# what does each room hold, and where is its checkpoint?
node tools/relay/server.mjs --data ./relay-data --inspect
```

`--inspect` prints each room's live log size, the record its checkpoint
marker names, and what attached clients have reported they cannot read. It
is **read-only** — no lock, no torn-tail repair, no writes — so it is safe
beside a running service, and it binds no port. Carriage is a fact about
live claims, so an offline inspection reports it as **unknown** rather than
empty: with nobody attached, nobody has said what they cannot read.

The serving flags are `--port`, `--host`, `--data`, and
`--on-corrupt fail|quarantine`.

## Backpressure

A relay writes bursts: a `stateRequest` replays a whole room. The reference
uses ordered lazy egress: it prepares one bounded UTF-8 payload per distinct
State and shares that reservation across readers, rendering one chunk at a
time. Aggregate stream reservations stay within the payload and chunk budgets
above. Later frames and controls wait behind preceding streams.

Both the large publisher and the service measure actual socket queued bytes.
They pace chunks at 10 ms intervals, pause against a 131,072-byte queue
threshold, and cancel on the bounded deadline or connection retirement.
Unobservable, invalid, negative or closed-socket diagnostics cause an explicit
failure; they never mean an empty queue. Small traffic keeps the legacy
`Connection(send, close)` API, while large publication requires measured
diagnostics. Ordinary queued traffic keeps the service's configurable 4 MiB
buffer bound. Cancellation releases volatile buffers and timers, not durable
candidate ownership.
The service starts each stream's deadline when it reaches the queue head;
waiting behind another stream does not consume that deadline. A Close cancels
the connection's pending streams and timers at once. A final ordinary refusal
may precede Close, but canceled chunks and their dependent controls do not.

## Client behaviour a relay can rely on

- **Readiness never waits for a relay** under `Auto`; the mesh decides.
- **Reconnect backoff** is 250 ms, 500 ms, 1 s, 2 s, then 5 s, reset after a
  healthy session. `SequencedOnly` retries under a readiness deadline
  (default 10 s), then fails once and closes.
- **Failover pauses nothing**: the client marks WebRTC as the delta path
  before reporting the fallback, pushes the digest it owed the mesh, asks
  its peers for state, and carries on — a transport changed, not a session.
- **The mesh stays informed**: while the relay is primary, peers get
  coalesced digests (one per 250 ms anti-entropy interval), and a peer merge
  that moves this replica's state is republished to the relay on the same
  interval.
- **Duplicates are free**: a delta arriving over both paths is one state
  change, because CRDT merge is idempotent and message ids are stable.
- **Refusals are reported**: a `skip` for the exact refused order, at once.
- **A checkpoint request uses the negotiated proof protocol**: freeze, State,
  then commit, as at attachment. A busy publication preserves any owed mesh
  update and sends it after the outstanding candidate resolves.
- **A resolved result confirms its frozen candidate only.**
  `on_prefix_resolved(FrozenProof, room_digest)` carries that identity through
  deferred State assembly. A newer pending publication still needs its own
  confirmation. An unchanged local state may regain durable-lane readiness
  with an empty room digest; retained tail still prevents a convergence claim.
- **A write that fails is a lane that failed**: every send is checked, and a
  write that did not reach an open socket retires the socket and arms the
  reconnect.
- **The relay's order is never quoted back into a document.** It appears in
  control frames such as frozen-proof `upTo` and `skip`'s `order`. Live
  accounting resets per socket; a durable frozen proof stays immutable.

## Implementing it

The protocol is a pure Gleam module with no I/O:
`src/watershed/crdt_relay.gleam`. `serve/3` takes a registry, a connection
id and a raw frame, and hands back the new registry, the socket and storage
writes to perform, and a diagnostic tag. Services use `serve_at` with their
clock, schedule `next_transfer_expiry`, and call `expire_incomplete` on time.
They perform `render_storage` before committing the new registry and consume
`render_egress` through an ordered writer. The old `render_sockets` helper
cannot represent `SendState` and fails explicitly for it; downstream services
must migrate that consumer rather than drop streams. `tools/relay/server.mjs` is a few
hundred lines of `ws` and `node:fs` on top of it, and `tools/relay/test.mjs`
runs the whole lifecycle against it — absent, attach, checkpoint, outage
edits, restart, converge — in a temporary directory.

A service in another language reimplements the same decisions. The pure
module's docstring is the specification; the tests in
`test/watershed/crdt_relay_test.gleam` are the executable form of it.
