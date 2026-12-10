# watershed changelog

## v0.2.0 - 2026-12-10

### Breaking

- Preserve JsonOt and RichTextOt transform history in formatVersion 2 summaries, and send rebased pending operations with matching embedded and outer references after delays or reconnects. A legacy document-only summary cannot supply a required pre-head window: loading needs adequate earlier history or stops with UnsupportedOtWindow, without automatic reconstruction. Older readers cannot read v2 summaries; coordinate client updates before publishing them. Attachments remain legacy version 1. Handle JsonOtWindowSnapshot, RichTextOtWindowSnapshot, and UnsupportedOtWindow in exhaustive matches. The channel snapshotFormatVersion attribute selects the decoder, so legacy JSON documents with window-shaped keys keep their original meaning.
- Fix JsonOt text0 UTF-16 offsets, invalid list indices, mixed instruction families, delete/replace preimages, and remote event paths in the optimistic view. Numeric-add (`na`, including zero) is unsupported because floating-point addition cannot preserve OT convergence; remove `number_add` calls and use deterministic numeric value replacements. `json_ot.invert`, `json_ot_kernel.invert`, and `json_ot_kernel.compose` now return `Result`; handle errors before using their operations. Text0 edits must not split surrogate pairs. Coordinate the client update: this is a json0 subset without `na` compatibility. Unsupported numeric-add history stops replay or checkpoint restoration before transport startup. Preserve the checkpoint and history and request owner-approved recovery; do not discard them or reinterpret additions as replacements. Existing pending ordinary-DDS checkpoint limitations remain unchanged, and stored numeric values remain readable.
- OrMap summary and snapshot imports retain the importing author's tally components and stored register timestamps, so the next local edit no longer silently loses. Register writes now fail explicitly when their logical clock is exhausted or their timestamp exceeds JavaScript's safe-integer range. `or_map_kernel.OrMapState` is now opaque to prevent mode/schema mismatches: construct it with `new`, `from_summary`, or `from_sequenced`, and replace field reads with the `mode`, `sequenced`, `optimistic`, `pending`, and `next_pending_message_id` accessors. Internal set-clock diagnostics use the read-only `set_clocks` accessor. Wire and summary formats are unchanged.
- JavaScript `runtime.subscribe_presence`, `runtime.subscribe_ripples`, and `watershed.subscribe_ripples` return `SubscriptionToken` instead of `Nil`. Migration: retain the token and call the matching `unsubscribe` function to detach the callback. Callers that must return `Nil` can discard the token with `let _ = subscribe_ripples(...)` followed by `Nil`. Presence tracking starts immediately on an already-ready document, and stopping a presence handle releases its callbacks and heartbeat. Cancellation and session retirement prevent later callbacks from receiving stale frames.
- Replace zero-argument lazy recursive declarations with typed recursive templates. Definition callbacks run once at declaration time; schema validation remains at compilation. Recursive codecs reuse the finite declaration instead of rebuilding it per value. Typed access and narrowing reuse compiled validation context, and operation delivery no longer materializes unrelated SharedTrees.
- Decode the BEAM transport `Dynamic` at the foreign boundary: `runtime_beam` transport and presence payloads are now `Json` instead of `Dynamic`. The `on_event` callback is `fn(String, Json) -> Nil`, `Msg.Inbound` carries `payload: Json`, and `PresenceState`, `PresenceDiff`, and `PresenceError` each carry `payload: Json`. Migration: consumers decode a payload with `json.parse(json.to_string(payload), your_decoder())` instead of running a `Dynamic` decoder. Trade-off: inbound frames now normalize `Dynamic` to `Json` once at the boundary and consumers decode from `Json`, which adds a serialization step on the inbound path over decoding `Dynamic` directly; the wire format and observable behavior are unchanged. This is a non-blocking performance cost and does not redesign the aquamarine transport or the runtime.
- Expand the remaining unit and shorthand identifiers: every `*_ms` name becomes `*_milliseconds`, `dir` becomes `directory` and `subdir` becomes `subdirectory`, `doc` becomes `document` (including the `*Doc` schema tags and each example `doc_schema` module, now `document_schema`), `env` becomes `environment`, and the `cp` codepoint folds in `client_id`/`presence` are named for what they carry.
- Bound large CRDT State synchronization with negotiated `state_chunks_v1`, transport-aware chunk widths, finite assembly reservations, and atomic capacity checks. Separate relay envelope and escaped-wrapper limits. Checkpoint publishers must negotiate `checkpoint_prefix_v1` and use immutable proof/commit controls; compaction retains later, skipped, and unproven traffic. Relay services must consume ordered `render_egress` streams and persist before acknowledging. Completed abandoned candidates remain occupied and blocked; no automatic recovery or legacy publication fallback.
- Rename every `op`/`ops` Gleam identifier to `operation`/`operations`: types such as `ChannelOp` and `PendingOp`, record fields such as `InFlight.operation` and `OutboundOperation.operation_type`, functions such as `ops_since_summary` and `encode_channel_op`, and the `watershed/rich_text/op_iterator` module. Wire keys, protocol tags, and the `watershed/wire/op` module path are unchanged.
- Rename the public conversion helpers to `x_to_y` or a precise domain verb: `or_map_kernel.mode_from_spec_string` becomes `spec_string_to_mode`, `json_ot.from_json_string` becomes `parse_json`, `rich_text.document_from_json_string` becomes `parse_document`, and `rich_text.delta_from_json_string` becomes `parse_delta`. Behavior, wire format, and return types are unchanged — identifiers only. Migration: update call sites to the new names.
- Rename the abbreviated sequence terms to their full domain names: `seq` and `sn` to `sequence_number`, `ref_seq` and `rsn` to `reference_sequence_number`, `csn` and `cseq` to `client_sequence_number`, `msn` and `min_seq` to `minimum_sequence_number`. This covers `channel.SequencedMeta`, `runtime_core.Core`, every kernel argument, and the `Diagnostics`-adjacent fields. The `refSeq` JSON key and the Phoenix `phx_ref` field are unchanged.
- Return a descriptive `Result` from the fallible send APIs that previously answered a bare `Bool`. `crdt_sequencer_js.send_envelope`, `attest`, and `declare_support` now return `Result(Nil, SendError)` with `RelayClosed`, `RelayNotReady`, or `SendFailed`; `p2p_transport_js.send` now returns `Result(Nil, SendError)` with `TransportClosed`, `UnknownPeer`, `ChannelNotOpen`, or `SendFailed`. Migration: replace `is_ok`-style boolean checks with a `case` on the `Result` (or `result.is_ok` where the reason is genuinely unused) and match the named `SendError` variants to react to each refusal.
- Fix RichTextOt composition rejecting emoji insertions when the other delta starts with a shorter operation. Reject string and null embeds at construction and validation so their lengths cannot change during a wire round trip. Migration: `rich_text_ot.insert_embed` now returns `Result(Operation, Error)` instead of `Operation`; handle the result before using the operation. Use the text insertion helpers for strings.
- Typed `set_child` and every `set_*_field` setter now return `Result(Nil, String)` and reject handles from another document runtime before changing the parent, including tree handles. Migration: propagate setter failures with `result.try`, handle them with `case`, or assert `Ok(Nil)` where ownership is guaranteed. Replace `result.map` with `result.try` when a creation callback now returns a setter result. Typed field resolution and `typed_children` bind relative markers in the parent datastore and reject a caller document from another runtime. All typed channel resolvers check the runtime channel kind, so a wrong-kind handle now fails at resolution instead of producing an unusable typed value. Raw JSON handle markers remain path-only references.
- Upgrade Spillway and Signet to compatible pinned revisions, fixing fresh dependency resolution and Cloudflare builds. Spillway message types now take a payload parameter: use `ConnectedMessage(Dynamic)`, `SequencedDocumentMessage(Dynamic)`, `DocumentMessage(Dynamic)`, `OpMessage(Dynamic)`, and `Nack(Dynamic)` at Watershed's wire boundary. Import `SignalMessage(Dynamic)` from `spillway/signals` and `SummaryContext` from `spillway/summary`. Supported feature dictionaries now contain `Bool` values; malformed inbound feature values remain unsupported. Fluid wire formats are unchanged.

### Changed

- Adopt Trellis for workspace task fan-out, changelogs, versioning, and tagging.
- Make `watershed` and `watershed/runtime` the JavaScript facade and runtime; rename the BEAM modules to `watershed_beam` and `watershed/runtime_beam`.

### Fixed

- Keep BEAM document state readable after fatal nacks, failed sends, and malformed frames. Upload frozen summaries outside the actor with cancellation and fresh submission sequence numbers. Run ordinary callbacks in isolated, ordered workers so they can read and edit the document without deadlocking it. Close the default receiver and socket when the actor exits or retires the connection.
- Preserve SharedTree detached node identity when a move followed by removal reuses the destination cell ID, so summaries and undo retain the removed nodes.
- Use consistent UTF-8 ordering for JSON object keys, rich-text attributes, set members, and multi-value register and OR-map outputs and events on JavaScript and Erlang. Normalize constructed nested attribute objects recursively, keeping the last duplicate value without reordering arrays or coercing numbers.
- Component runtimes release root subscriptions and cancel queued work on shutdown or instance retirement. Unexpected operations release execution ownership, and accepted source commands stay accepted when downstream dispatch stops or fails. Startup uses the supplied workspace and adopts observed root replacements.
- Workspace ensure waits for initial synchronization, acknowledges a complete seed, and adopts the root field's winning workspace. Adoption retries missing or still-attaching nested channels without creating replacements.
- Retain detached SharedDirectory edits on attachment, report accurate rollback value changes, and notify pending nested descendants when their parent is disposed.
- Clear SharedTree redo after local commits without revertibles, restore exhausted detached-root allocation from summaries, accept alias ranges ending at the maximum safe ID, and reject unfinalized remote IDs while preserving local eager allocation.
- Browser sessions fail initial readiness on terminal channel errors and expire summary attempts after nine seconds without discarding pending edits or checkpoint history. Persistence status observers cannot interrupt saves. Signaling timeouts retire their sockets and timers, and early ICE queues have count, UTF-8 byte, room-size and expiry bounds. Sluice close removes membership, ripple presence rejects nonpositive effective timing, and each logical advance runs a finite timer turn.
- Return an error when resolving the root of a closed BEAM document. Add cancellable BEAM channel subscriptions that return the narrowly typed subject and an unsubscribe token, including typed maps and fields. Unsubscribe is idempotent and safe when the runtime closes; messages already delivered remain queued.
- Fix client_id.to_int hash arithmetic on JavaScript to match the exact BEAM result (#24). Valid numeric suffixes keep their existing values. Upgrade all consumers of a document together: older JavaScript clients can derive different hash identities, so mixed old/new clients are not compatible.
- Restore the local channel-allocation counter when importing a CRDT snapshot under the same replica identity, so new channels preserve existing contents and descriptors. Reject occupied channel addresses and exhausted author counters, and validate address counters within the exact integer range shared by Erlang and JavaScript.
- FifoWorkQueue rejects an acquire id that already holds an item without losing held or queued work, and reports AcquireIdInUse to the local requester. Job summaries and disconnect releases now use the same Unicode order on Erlang and JavaScript.
- Preserve SharedMap key iteration order through document summaries, including numeric-string keys, external blobs, and routed handles. Legacy summaries retain Fluid's numeric-property ordering.
- Closing a peer document releases its channel subscriptions. If a subscriber closes the document during a merge, it no longer receives later events from that merge.
- Reconnect resubmission includes IDs allocated while rebasing the final SharedTree batch, even when earlier stale operations are dropped.
- Accept handle markers with `payloadPending: false` and reject malformed pending flags. Parse and collect valid multi-segment handle addresses for attachment discovery. Reject percent-decoded colon and slash inside handle path components, and reject tenant identifiers with literal URL separators or surrounding whitespace.
- Summary publication sends deferred channel attachments before its proposal. Coalescing queued operations preserves reserved client sequence numbers, so later edits cannot reuse a summary proposal's number.
- Summary publication now matches the proposal's author and client sequence number on JavaScript and BEAM. A peer's publication or rejection can no longer settle your pending summary, and late uploads or timeouts from an earlier connection cannot settle a newer attempt.
- Update HTTP/2 transport dependencies to remediate CVE-2026-113431.

Refresh the locked Gun and Cowlib versions to 2.8.0 and 2.22.0. Cowlib now bounds decoded HTTP/2 header-list sizes, preventing unbounded allocation from compressed headers.

Include compatible Lattice patch releases with observed-remove-set pruning and snapshot validation fixes.
- WebRTC document channels now use ordered, reliable delivery so state requests cannot overtake Hello and disconnect valid peers during initial sync. Messages received before a valid Hello are still rejected.

### Performance

- Rich-text delta and document builders avoid repeated prefix traversals. LZ4 match copies use indexed history chunks and preserve overlapping copies. SharedTree allocation, materialization, and schema validation handle deep trees without using the JavaScript call stack.

## Unreleased

- **Breaking:** Rename `SharedRichText` to `RichTextOt`. Use `rich_text_ot`
  and the `*_rich_text_ot` APIs. The `richTextOt` channel tag replaces
  `richText`, so old clients and saved rich-text channels are not compatible.

- **Breaking:** Rename `SharedSequence` to `SequenceCrdt` and `SharedText` to
  `TextCrdt`. Use `sequence_crdt_*` and `text_crdt_*` for their operations.
  The new `sequenceCrdt` and `textCrdt` channel and operation tags are not
  compatible with old clients or saved channels.

- **Breaking:** Rename `RegisterCollection` to `RegisterMap` on both targets
  and in the Lustre adapter. Use `register_map_*` for register operations.
  The new `registerMap` and `registerMapWrite` wire tags are not compatible
  with old clients or saved register maps.

- **Breaking:** Rename `OrderedCollection` to `FifoWorkQueue` on both targets
  and in the Lustre adapter. Use `fifo_work_queue_*` for queue operations,
  including `fifo_work_queue_items` to read queued items. The channel and
  operation wire tags change; old clients and saved queues are not compatible.

- Add optional argument labels to SharedTree schema-authoring builders, so
  declarations can name their factory, type, element, property, and projection
  functions at call sites. Existing positional calls remain supported.

- **Breaking:** High-level SharedTree creation, opening, inspection, and
  resolution APIs accept `schema_builder.Root(a)` instead of `Compiled(a)`.
  Pass the root declaration directly; the API compiles it and reports
  declaration failures as `tree/error.InvalidSchema`. Explicit compilation
  remains available for snapshot codecs and low-level runtime APIs.
