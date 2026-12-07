//// JavaScript runtime for the SharedMap client — the browser counterpart of
//// the Erlang `watershed/runtime_beam` OTP actor.
////
//// This module has the same responsibilities as that actor: the handshake, the
//// CSN and RSN stamps, the order of the inbound frames, the catch-up after a
//// gap, the reconnect and reconcile, and the event fan-out. It drives the
//// *same* pure core, which is `runtime_core`, `wire`, and `map_kernel`. It uses
//// no OTP. The state is in a mutable cell, and the Phoenix transport delivers
//// its events through callbacks.
////
//// A bootstrap retains validated live operations through summary and prefix
//// loads. Each bootstrap permits at most 10,000 operations and 16 MiB of
//// UTF-8 payloads before readiness. An overflow fails the connection.
//// These limits count live catch-up traffic across all bootstrap drain batches.
//// Rejoin, close, and failure invalidate pending HTTP completions.
////
//// Subscriber and outcome callbacks observe committed state. Their exceptions
//// go to the platform error reporter and do not stop protocol processing or
//// other observers.
////
//// A seeded tree uses the checked bootstrap path. It does not load or publish
//// a Fluid summary. Reconnect retains pending tree edits and the compressor.
////
//// JavaScript target only. `@target(javascript)` gates the module.

@target(javascript)
import gleam/bool
@target(javascript)
import gleam/dict.{type Dict}
@target(javascript)
import gleam/dynamic.{type Dynamic}
@target(javascript)
import gleam/int
@target(javascript)
import gleam/javascript/promise.{type Promise}
@target(javascript)
import gleam/json.{type Json}
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{type Option, None, Some}
@target(javascript)
import gleam/result
@target(javascript)
import gleam/string
@target(javascript)
import gleam/uri

@target(javascript)
import spillway/message.{type ConnectMessage}
@target(javascript)
import spillway/signals.{type SignalMessage}
@target(javascript)
import spillway/summary.{type SummaryContext}
@target(javascript)
import spillway/types.{WriteMode}

@target(javascript)
import spillway/nack.{type Nack}
@target(javascript)
import watershed/callback_js
@target(javascript)
import watershed/channel.{
  type ChannelEvent, type Resolution, AcquireResolved, ClaimResolved,
}
@target(javascript)
import watershed/claims_kernel
@target(javascript)
import watershed/container
@target(javascript)
import watershed/fifo_work_queue_kernel
@target(javascript)
import watershed/fluid_ids
@target(javascript)
import watershed/git_storage
@target(javascript)
import watershed/id
@target(javascript)
import watershed/json_ot
@target(javascript)
import watershed/or_map_kernel.{type OrMapMode, type OrMapValue}
@target(javascript)
import watershed/pact_map_kernel
@target(javascript)
import watershed/recovery
@target(javascript)
import watershed/register_map_kernel.{type ReadPolicy}
@target(javascript)
import watershed/rich_text_ot
@target(javascript)
import watershed/runtime_core
@target(javascript)
import watershed/summary_policy
@target(javascript)
import watershed/task_manager_kernel
@target(javascript)
import watershed/text_crdt_kernel
@target(javascript)
import watershed/transport_js.{type Cell}
@target(javascript)
import watershed/tree as tree_api
@target(javascript)
import watershed/tree/error as tree_error
@target(javascript)
import watershed/tree/forest
@target(javascript)
import watershed/tree/live_types as tree_live
@target(javascript)
import watershed/tree/node
@target(javascript)
import watershed/tree/schema as tree_schema
@target(javascript)
import watershed/tree/schema_builder as tree_builder
@target(javascript)
import watershed/tree/types as tree_types
@target(javascript)
import watershed/tree_kernel
@target(javascript)
import watershed/wire
@target(javascript)
import watershed/wire/fluid_document
@target(javascript)
import watershed/wire/fluid_summary
@target(javascript)
import watershed/wire/socket
@target(javascript)
import watershed/wire/summary_blob

@target(javascript)
/// The server nacks a submission of more than 100 operations. Split a resubmit
/// into chunks to stay below that limit.
const max_operations_per_submission = 100

// ─────────────────────────────────────────────────────────────────────────────
// Transport seam
//
// The runtime talks to floodgate through an injectable `Transport` rather than
// calling `transport_js` directly, so the in-memory hub (see `watershed/hub`)
// can supply an alternate transport for deterministic app tests. The concrete
// link (a phoenix `Channel`, a hub cell) is captured inside the closures of a
// `TransportHandle`, so no connection-specific type leaks into `State`.
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// The outbound operations of a live connection. `push` carries the wire event
/// and its JSON payload. `close` shuts the connection down. `drop` forces the
/// reconnect path, which for Phoenix is a socket drop that joins again by
/// itself.
///
/// `hold` and `resume` are `drop`, split into two steps. `drop` goes away and
/// comes back in one step. That shape is correct for a fault injection, and
/// incorrect for an offline mode, because there is no interval in the middle to
/// edit in. A held connection stays held until a `resume` call. The runtime
/// keeps its core in both forms, so an edit from that interval is still there,
/// and the rejoin sends it.
pub type TransportHandle {
  TransportHandle(
    push: fn(String, Json) -> Nil,
    close: fn() -> Nil,
    drop: fn() -> Nil,
    hold: fn() -> Nil,
    resume: fn() -> Nil,
  )
}

@target(javascript)
/// How a transport reports its inbound frames and its join and close lifecycle
/// back to the runtime. Phoenix calls these functions from its socket. The hub
/// calls them at an explicit delivery.
pub type TransportCallbacks {
  TransportCallbacks(
    on_event: fn(String, String) -> Nil,
    /// This callback runs after every successful join. It is also the hook for
    /// a new handshake.
    on_join: fn() -> Nil,
    on_close: fn() -> Nil,
  )
}

@target(javascript)
/// A replaceable connection to a floodgate-shaped server. `connect` opens the
/// link, connects the callbacks, and returns the handle for the outbound
/// frames.
///
/// Callbacks raised during `connect` are processed in arrival order after the
/// returned handle is installed.
/// Synchronous replies during that drain remain in the same queue. Normal
/// traffic uses direct callbacks after construction finishes.
pub type Transport {
  Transport(connect: fn(TransportCallbacks) -> TransportHandle)
}

@target(javascript)
type TransportEvent {
  TransportJoined
  TransportClosed
  TransportReceived(event: String, payload: String)
}

@target(javascript)
pub type ClaimSubmitReply {
  Pending(outcome: Promise(claims_kernel.ClaimOutcome))
  AlreadyClaimed(current_value: Json)
  AlreadyPendingLocally
  WrongChannelType
}

@target(javascript)
/// One ordered inbox for the presence lane. It carries the data frames and the
/// connection lifecycle events that a presence driver must react to.
///
/// The two share one channel on purpose. A driver that learned about a lost
/// session from one source, and about the diffs from another source, could
/// apply a diff that belongs to a dead session. One stream cannot represent
/// that order.
pub type PresenceFrame {
  /// A `presence_state` snapshot, which the runtime does not decode. The
  /// runtime has no decoder for the metadata of the application, and the
  /// operation lane does have one. The payload is the raw event JSON, a typed
  /// boundary the typed driver decodes with its own `presence.config_decoder`.
  PresenceState(payload: String)
  PresenceDiff(payload: String)
  PresenceError(payload: String)
  /// A new document session settled. The frame carries a new client id from
  /// the server, and the features that this handshake negotiated. The runtime
  /// sends it after the first handshake and after every reconnect, and a
  /// driver rejoins on it.
  PresenceSession(client_id: String, presence_v1: Bool)
  /// The session ended. Every presence that the server held for it is gone.
  PresenceSessionLost
}

@target(javascript)
type Subscriber {
  Subscriber(
    id: String,
    address: String,
    selector: tree_types.CheckoutSelector,
    handler: fn(ChannelEvent) -> Nil,
  )
}

@target(javascript)
type TreeCommitSubscriber {
  TreeCommitSubscriber(
    id: String,
    address: String,
    selector: tree_types.CheckoutSelector,
    handler: TreeSubscriptionHandler,
    typed_view: Option(tree_live.ViewToken),
  )
}

@target(javascript)
type TreeSubscriptionHandler {
  CommitHandler(fn(TreeCommitEvent) -> Nil)
  ChangeHandler(fn(tree_kernel.TreeEvent) -> Nil)
}

@target(javascript)
type Phase {
  Connecting
  /// The socket is closed and the runtime is doing the handshake again. This
  /// state holds the core from before the reconnect.
  Reconnecting(core: runtime_core.Core)
  SuspendedPendingTree(core: runtime_core.Core, reason: String)
  /// The runtime is connected. `resubmit_at` is `Some(checkpoint)` while a
  /// reconnect still catches up to the point at which the runtime can resubmit
  /// the operations with no ack. It is `None` after the runtime is
  /// synchronized.
  Ready(core: runtime_core.Core, resubmit_at: Option(Int))
  Failed(reason: String)
}

@target(javascript)
type PendingSummary {
  PendingSummary(
    tree_id: String,
    client_id: String,
    client_sequence_number: Int,
    proposal_sequence_number: Option(Int),
    snapshot_sequence_number: Int,
    attempt_id: Int,
    resolve: fn(Result(String, String)) -> Nil,
    cancel_deadline: fn() -> Nil,
  )
}

@target(javascript)
type TreeCommitDelivery {
  AwaitingTreeCommitDelivery
  EarlyTreeCommitSettlement(tree_types.TreeCommitOutcome)
}

@target(javascript)
type TreeRevertibleDisposal {
  TreeRevertibleDisposal(
    revertible: TreeRevertible,
    handler: fn(TreeRevertible) -> Nil,
  )
}

@target(javascript)
type State {
  State(
    closed: Bool,
    connect_message: ConnectMessage,
    seed: Option(runtime_core.BootstrapSeed),
    /// The base HTTP or HTTPS URL for the git-storage calls, which the
    /// summaries use. It comes from the Phoenix socket URL. floodgate serves
    /// the socket and the REST API from one origin.
    http_base_url: String,
    channel: Option(TransportHandle),
    phase: Phase,
    subscribers: List(Subscriber),
    tree_commit_subscribers: List(TreeCommitSubscriber),
    tree_commit_settlements: Dict(
      #(String, tree_types.CheckoutSelector, fluid_ids.StableId),
      List(fn(tree_types.TreeCommitOutcome) -> Nil),
    ),
    tree_commit_deliveries: Dict(
      #(String, tree_types.CheckoutSelector, fluid_ids.StableId),
      TreeCommitDelivery,
    ),
    tree_change_deliveries: List(String),
    tree_revertible_disposals: List(TreeRevertibleDisposal),
    /// The subscribers for the ephemeral ripples. A ripple belongs to one
    /// document and does not sequence, so the fan-out is separate from the
    /// operation event stream.
    ripple_subscribers: List(#(String, fn(SignalMessage(Dynamic)) -> Nil)),
    /// The subscribers on the presence lane. Presence does not sequence and
    /// never touches the core, the same as a ripple.
    presence_subscribers: List(#(String, fn(PresenceFrame) -> Nil)),
    ephemeral_subscription_ids: Dict(String, Nil),
    /// What the handshake of the *current* connection announced. This field is
    /// on `State`, and not on the core, and that is deliberate. The core stays
    /// intact across a reconnect. A capability on the core would thus outlive
    /// the connection that negotiated it, and it could claim support on a
    /// server that does not have it.
    supported_features: Dict(String, Bool),
    writable: Bool,
    alias_waiters: Dict(
      #(String, String),
      List(fn(Result(container.AliasResult, String)) -> Nil),
    ),
    claim_waiters: Dict(
      #(String, String),
      fn(claims_kernel.ClaimOutcome) -> Nil,
    ),
    /// The pending acquires on a FIFO work queue, which wait for their
    /// sequenced outcome, keyed by `#(address, acquire_id)`.
    acquire_waiters: Dict(
      #(String, String),
      fn(fifo_work_queue_kernel.AcquireOutcome) -> Nil,
    ),
    on_ready: fn(Result(Nil, String)) -> Nil,
    ready_fired: Bool,
    bootstrap_generation: Int,
    bootstrap: Option(Bootstrap),
    /// The automatic summarization policy. The value is `None` when disabled.
    /// This field is on `State`, and not on the
    /// core, because it is part of the configuration of this client, and not
    /// part of the document.
    auto_summary: Option(summary_policy.Policy),
    /// Whether a summarization wake-up is scheduled already. Without this flag,
    /// a busy document would arm a new timer for every sequenced operation.
    summary_armed: Bool,
    pending_summary: Option(PendingSummary),
    next_summary_attempt_id: Int,
    /// Hold an attachment until the current JavaScript turn ends.
    /// Later synchronous edits can join the same transport batch.
    pending_outbound: List(wire.OutboundOperation),
    outbound_flush_armed: Bool,
    /// How the runtime schedules delayed work. In production it uses the real
    /// `setTimeout` function. The in-memory hub substitutes its logical clock,
    /// so `sluice_js.advance` drives the delay window of the policy, and not
    /// the elapsed time.
    scheduler: transport_js.Scheduler,
  )
}

@target(javascript)
type Bootstrap {
  Bootstrap(
    batches: List(List(wire.SequencedEnvelope)),
    operation_count: Int,
    payload_bytes: Int,
    draining: Bool,
  )
}

@target(javascript)
/// An opaque handle to a running document runtime.
pub opaque type Runtime {
  Runtime(cell: Cell(State))
}

@target(javascript)
/// A token for one subscription, which a caller can remove.
pub opaque type SubscriptionToken {
  SubscriptionToken(runtime: Runtime, id: String)
}

@target(javascript)
pub type TreeRevertibleStatus {
  RevertibleValid
  RevertibleDisposed
}

@target(javascript)
pub opaque type TreeRevertible {
  TreeRevertible(
    runtime: Runtime,
    address: String,
    selector: tree_types.CheckoutSelector,
    id: tree_types.RevertibleId,
    revision: fluid_ids.StableId,
  )
}

@target(javascript)
pub type TreeCommitEvent {
  TreeCommitEvent(
    kind: tree_types.TreeCommitKind,
    local: Bool,
    get_revertible: Option(fn() -> Result(TreeRevertible, tree_error.Error)),
    on_settled: Option(
      fn(fn(tree_types.TreeCommitOutcome) -> Nil) ->
        Result(Nil, tree_error.Error),
    ),
  )
}

@target(javascript)
/// Runtime state that you can read but not change, for diagnostics and for the
/// example tools.
pub type Diagnostics {
  Diagnostics(
    phase: String,
    client_id: Option(String),
    last_seen_sequence_number: Option(Int),
    next_client_sequence_number: Option(Int),
    in_flight_count: Int,
    buffered_out_of_order_count: Int,
    resubmit_checkpoint: Option(Int),
    synced: Bool,
    /// The operations that sequenced after the newest checkpoint that this
    /// client knows about. An automatic summarization policy compares this
    /// count with its threshold, and a client that joins replays these
    /// operations on top of that checkpoint.
    operations_since_summary: Int,
    /// Whether an automatic summarization attempt is scheduled and waits for
    /// its delay window. The value is always `False` without a policy.
    summary_pending: Bool,
  )
}

@target(javascript)
/// Start a runtime. The function opens the Phoenix socket, joins the topic, and
/// starts the handshake. `on_ready` runs one time. It gives `Ok(Nil)` after the
/// document bootstraps, or `Error(reason)` when the server refuses the
/// connection.
pub fn start(
  url url: String,
  topic topic: String,
  connect_message connect_message: ConnectMessage,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Runtime {
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport(
    http_base_url: http_base_from_socket_url(url),
    connect_message: connect_message,
    transport: phoenix_transport(url, topic, join_payload),
    on_ready: on_ready,
  )
}

@target(javascript)
/// Start a live runtime and observe each transport push before it is sent.
pub fn start_observing(
  url url: String,
  topic topic: String,
  connect_message connect_message: ConnectMessage,
  observe_push observe_push: fn(String, Json) -> Nil,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Runtime {
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport(
    http_base_url: http_base_from_socket_url(url),
    connect_message: connect_message,
    transport: observing_transport(
      phoenix_transport(url, topic, join_payload),
      observe_push,
    ),
    on_ready: on_ready,
  )
}

@target(javascript)
fn observing_transport(
  transport: Transport,
  observe_push: fn(String, Json) -> Nil,
) -> Transport {
  let Transport(connect) = transport
  Transport(connect: fn(callbacks) {
    let TransportHandle(push, close, drop, hold, resume) = connect(callbacks)
    TransportHandle(
      push: fn(event, payload) {
        observe_push(event, payload)
        push(event, payload)
      },
      close: close,
      drop: drop,
      hold: hold,
      resume: resume,
    )
  })
}

@target(javascript)
/// Start a runtime against any transport. The live `start` function, which uses
/// Phoenix, calls this function, and so does the in-memory hub test driver.
/// `http_base_url` supplies the REST summary API only. A transport that serves
/// no such API can pass any value.
pub fn start_with_transport(
  http_base_url http_base_url: String,
  connect_message connect_message: ConnectMessage,
  transport transport: Transport,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Runtime {
  start_with_optional_seed(
    http_base_url,
    connect_message,
    transport,
    None,
    None,
    on_ready,
  )
}

@target(javascript)
pub fn start_with_seed(
  url url: String,
  topic topic: String,
  connect_message connect_message: ConnectMessage,
  seed seed: runtime_core.BootstrapSeed,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Runtime {
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport_and_seed(
    http_base_url: http_base_from_socket_url(url),
    connect_message: connect_message,
    transport: phoenix_transport(url, topic, join_payload),
    seed: seed,
    on_ready: on_ready,
  )
}

@target(javascript)
pub fn start_with_transport_and_seed(
  http_base_url http_base_url: String,
  connect_message connect_message: ConnectMessage,
  transport transport: Transport,
  seed seed: runtime_core.BootstrapSeed,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Runtime {
  start_with_optional_seed(
    http_base_url,
    connect_message,
    transport,
    Some(seed),
    None,
    on_ready,
  )
}

@target(javascript)
/// Resume a persisted checkpoint with fresh credentials.
pub fn start_with_checkpoint(
  url url: String,
  topic topic: String,
  connect_message connect_message: ConnectMessage,
  checkpoint checkpoint: Json,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Result(Runtime, String) {
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport_and_checkpoint(
    http_base_url: http_base_from_socket_url(url),
    connect_message: connect_message,
    transport: phoenix_transport(url, topic, join_payload),
    checkpoint: checkpoint,
    on_ready: on_ready,
  )
}

@target(javascript)
pub fn start_with_transport_and_checkpoint(
  http_base_url http_base_url: String,
  connect_message connect_message: ConnectMessage,
  transport transport: Transport,
  checkpoint checkpoint: Json,
  on_ready on_ready: fn(Result(Nil, String)) -> Nil,
) -> Result(Runtime, String) {
  use view_id <- result.try(
    fluid_ids.stable_id(id.uuid_v4()) |> result.map_error(string.inspect),
  )
  use core <- result.try(recovery.restore(
    checkpoint,
    tenant: connect_message.tenant_id,
    document: connect_message.document_id,
    view_id: view_id,
  ))
  Ok(start_with_optional_seed(
    http_base_url,
    connect_message,
    transport,
    None,
    Some(core),
    on_ready,
  ))
}

@target(javascript)
/// Flush queued submissions, then capture one atomic runtime state.
pub fn pending_checkpoint(runtime: Runtime) -> Result(Json, String) {
  flush_outbound(runtime.cell)
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, None) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      recovery.capture(
        core,
        tenant: state.connect_message.tenant_id,
        document: state.connect_message.document_id,
      )
    _ -> Error("checkpoint requires a settled document connection")
  }
}

@target(javascript)
fn start_with_optional_seed(
  http_base_url: String,
  connect_message: ConnectMessage,
  transport: Transport,
  seed: Option(runtime_core.BootstrapSeed),
  recovered: Option(runtime_core.Core),
  on_ready: fn(Result(Nil, String)) -> Nil,
) -> Runtime {
  let cell =
    transport_js.new_cell(State(
      closed: False,
      connect_message: connect_message,
      seed: seed,
      http_base_url: http_base_url,
      channel: None,
      phase: case recovered {
        Some(core) -> Reconnecting(core)
        None -> Connecting
      },
      subscribers: [],
      tree_commit_subscribers: [],
      tree_commit_settlements: dict.new(),
      tree_commit_deliveries: dict.new(),
      tree_change_deliveries: [],
      tree_revertible_disposals: [],
      ripple_subscribers: [],
      presence_subscribers: [],
      ephemeral_subscription_ids: dict.new(),
      supported_features: dict.new(),
      writable: False,
      claim_waiters: dict.new(),
      alias_waiters: dict.new(),
      acquire_waiters: dict.new(),
      on_ready: on_ready,
      ready_fired: False,
      bootstrap_generation: 0,
      bootstrap: None,
      auto_summary: case recovered, seed {
        Some(_), _ -> None
        None, Some(seed) ->
          case runtime_core.seed_has_tree(seed) {
            True -> None
            False -> Some(summary_policy.policy())
          }
        None, None -> Some(summary_policy.policy())
      },
      summary_armed: False,
      pending_summary: None,
      next_summary_attempt_id: 0,
      pending_outbound: [],
      outbound_flush_armed: False,
      scheduler: transport_js.real_scheduler(),
    ))

  let constructing = transport_js.new_cell(Some([]))
  let handle =
    transport.connect(
      TransportCallbacks(
        on_event: fn(event, payload) {
          transport_event(cell, constructing, TransportReceived(event, payload))
        },
        on_join: fn() { transport_event(cell, constructing, TransportJoined) },
        on_close: fn() { transport_event(cell, constructing, TransportClosed) },
      ),
    )

  cell_set(cell, State(..cell_get(cell), channel: Some(handle)))
  drain_transport_start(cell, constructing)
  Runtime(cell: cell)
}

@target(javascript)
fn transport_event(
  cell: Cell(State),
  constructing: Cell(Option(List(TransportEvent))),
  event: TransportEvent,
) -> Nil {
  case transport_js.get_cell(constructing) {
    Some(events) -> transport_js.set_cell(constructing, Some([event, ..events]))
    None -> deliver_transport_event(cell, event)
  }
}

@target(javascript)
fn drain_transport_start(
  cell: Cell(State),
  constructing: Cell(Option(List(TransportEvent))),
) -> Nil {
  case transport_js.get_cell(constructing) {
    None -> Nil
    Some([]) -> transport_js.set_cell(constructing, None)
    Some(events) -> {
      transport_js.set_cell(constructing, Some([]))
      events
      |> list.reverse
      |> list.each(fn(event) { deliver_transport_event(cell, event) })
      drain_transport_start(cell, constructing)
    }
  }
}

@target(javascript)
fn deliver_transport_event(cell: Cell(State), event: TransportEvent) -> Nil {
  case cell_get(cell).phase {
    Failed(_) | SuspendedPendingTree(_, _) -> Nil
    _ ->
      case event {
        TransportJoined -> on_join(cell)
        TransportClosed -> on_close(cell)
        TransportReceived(event, payload) -> on_event(cell, event, payload)
      }
  }
}

@target(javascript)
/// The default transport: a Phoenix socket over `transport_js`. Phoenix joins
/// again by itself after a socket drop, and it runs `on_join` again. The runtime
/// thus never calls `connect` a second time.
fn phoenix_transport(
  url: String,
  topic: String,
  join_payload: Json,
) -> Transport {
  Transport(connect: fn(callbacks: TransportCallbacks) -> TransportHandle {
    let channel =
      transport_js.connect(
        url: url,
        topic: topic,
        join_payload: json.to_string(join_payload),
        on_event: callbacks.on_event,
        on_join: callbacks.on_join,
        on_close: callbacks.on_close,
      )
    TransportHandle(
      push: fn(event, payload) {
        transport_js.push(channel, event, json.to_string(payload))
      },
      close: fn() { transport_js.close(channel) },
      drop: fn() { transport_js.drop_socket(channel) },
      hold: fn() { transport_js.hold_socket(channel) },
      resume: fn() { transport_js.resume_socket(channel) },
    )
  })
}

// ─────────────────────────────────────────────────────────────────────────────
// Public edits / reads / events
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
pub fn set(runtime: Runtime, address: String, key: String, value: Json) -> Nil {
  edit(runtime.cell, fn(core) { runtime_core.set(core, address, key, value) })
}

@target(javascript)
pub fn set_checked(
  runtime: Runtime,
  address: String,
  key: String,
  value: Json,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.set(core, address, key, value)
  })
}

@target(javascript)
pub fn delete(runtime: Runtime, address: String, key: String) -> Nil {
  edit(runtime.cell, fn(core) { runtime_core.delete(core, address, key) })
}

@target(javascript)
pub fn delete_checked(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.delete(core, address, key)
  })
}

@target(javascript)
pub fn clear(runtime: Runtime, address: String) -> Nil {
  edit(runtime.cell, fn(core) { runtime_core.clear(core, address) })
}

@target(javascript)
pub fn get(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(Json, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.get(_, address, key))
}

@target(javascript)
pub fn entries(runtime: Runtime, address: String) -> List(#(String, Json)) {
  read(runtime.cell, [], runtime_core.entries(_, address))
}

@target(javascript)
pub fn keys(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.keys(_, address))
}

@target(javascript)
pub fn size(runtime: Runtime, address: String) -> Int {
  read(runtime.cell, 0, runtime_core.size(_, address))
}

@target(javascript)
pub fn has(runtime: Runtime, address: String, key: String) -> Bool {
  result.is_ok(get(runtime, address, key))
}

@target(javascript)
/// Increment the counter at `address` optimistically. A negative amount
/// decrements it.
pub fn increment(runtime: Runtime, address: String, amount: Int) -> Nil {
  edit(runtime.cell, fn(core) { runtime_core.increment(core, address, amount) })
}

@target(javascript)
/// The optimistic value of the counter. The result is `Error(Nil)` when the address
/// does not exist, and when it does not name a counter channel.
pub fn counter_value(runtime: Runtime, address: String) -> Result(Int, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.counter_value(_, address))
}

@target(javascript)
/// Apply a signed update to the PN-counter at `address` optimistically. A
/// negative amount decrements it.
pub fn pn_counter_update(
  runtime: Runtime,
  address: String,
  amount: Int,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.pn_counter_update(core, address, amount)
  })
}

@target(javascript)
/// The optimistic value of the PN-counter. The result is `Error(Nil)` when the
/// address does not exist, and when it does not name a PN-counter channel.
pub fn pn_counter_value(runtime: Runtime, address: String) -> Result(Int, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.pn_counter_value(_, address))
}

@target(javascript)
/// Add `amount` to the grow-only counter at `address`. The result is an error
/// with a description when the amount is negative.
pub fn g_counter_increment(
  runtime: Runtime,
  address: String,
  amount: Int,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.g_counter_increment(core, address, amount)
  })
}

@target(javascript)
/// The optimistic value of the grow-only counter. The result is `Error(Nil)`
/// when the address does not exist, and when it does not name a GCounter
/// channel.
pub fn g_counter_value(runtime: Runtime, address: String) -> Result(Int, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.g_counter_value(_, address))
}

@target(javascript)
/// Set the register with the runtime wall clock. Return channel and clock
/// failures to the caller.
pub fn lww_register_set(
  runtime: Runtime,
  address: String,
  value: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.lww_register_set(
      core,
      address,
      value,
      transport_js.now_milliseconds(),
    )
  })
}

@target(javascript)
/// Read the optimistic value. Return `Error(Nil)` if the address does not
/// name an LWW-register channel.
pub fn lww_register_value(
  runtime: Runtime,
  address: String,
) -> Result(String, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.lww_register_value(_, address))
}

@target(javascript)
pub fn create_lww_map(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitLwwMap, "create_lww_map")
}

@target(javascript)
pub fn lww_map_set(
  runtime: Runtime,
  address: String,
  key: String,
  value: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.lww_map_set(
      core,
      address,
      key,
      value,
      transport_js.now_milliseconds(),
    )
  })
}

@target(javascript)
pub fn lww_map_remove(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.lww_map_remove(
      core,
      address,
      key,
      transport_js.now_milliseconds(),
    )
  })
}

@target(javascript)
pub fn lww_map_get(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(String, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.lww_map_get(_, address, key))
}

@target(javascript)
pub fn lww_map_entries(
  runtime: Runtime,
  address: String,
) -> List(#(String, String)) {
  read(runtime.cell, [], runtime_core.lww_map_entries(_, address))
}

@target(javascript)
pub fn lww_map_keys(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.lww_map_keys(_, address))
}

@target(javascript)
/// Propose `value` for `key` in the PactMap at `address`. This write is a
/// consensus write, and it is not optimistic. The value takes effect only after
/// the `Set` operation sequences, and after the `Accept` operation that follows
/// it settles the quorum.
pub fn pact_map_set(
  runtime: Runtime,
  address: String,
  key: String,
  value: Json,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.pact_map_set(core, address, key, value)
  })
}

@target(javascript)
/// Propose a delete for `key` in the PactMap at `address`. A delete writes a
/// tombstone.
pub fn pact_map_delete(runtime: Runtime, address: String, key: String) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.pact_map_delete(core, address, key)
  })
}

@target(javascript)
/// The accepted value of the PactMap for `key`. The result is `Error(Nil)` when the
/// value is pending, when the key is absent, and when the address does not name
/// a PactMap channel.
pub fn pact_map_get(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(Json, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.pact_map_get(_, address, key))
}

@target(javascript)
/// Every key with an accepted pact or a pending pact, in the PactMap at
/// `address`.
pub fn pact_map_keys(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.pact_map_keys(_, address))
}

@target(javascript)
/// Whether `key` has a pending value, which a client proposed and no room has
/// accepted yet.
pub fn pact_map_is_pending(
  runtime: Runtime,
  address: String,
  key: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.pact_map_is_pending(_, address, key))
}

@target(javascript)
/// The pending proposal for `key`, which is the value with the signoff list that
/// it waits on. The result is `Error(Nil)` when nothing is pending.
pub fn pact_map_pending(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(pact_map_kernel.Pending, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.pact_map_pending(_, address, key))
}

@target(javascript)
/// The accepted entry for `key`, which is the value with its sequence number.
/// The result is `Error(Nil)` when the key has no accepted value.
pub fn pact_map_get_with_details(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(pact_map_kernel.Accepted, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.pact_map_get_with_details(
    _,
    address,
    key,
  ))
}

@target(javascript)
/// Append `value` to the FIFO work queue at `address`. An attached channel
/// is not optimistic, and the value takes effect when the operation sequences.
/// A detached channel adds the value immediately.
pub fn fifo_work_queue_add(
  runtime: Runtime,
  address: String,
  value: Json,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.fifo_work_queue_add(core, address, value)
  })
}

@target(javascript)
/// Acquire the head of the FIFO work queue at `address`, and return the new
/// acquire id for a later `fifo_work_queue_complete` or `fifo_work_queue_release` call. The
/// acquired item arrives in the `Acquired` event, because the queue is not
/// optimistic.
pub fn fifo_work_queue_acquire(runtime: Runtime, address: String) -> String {
  let acquire_id = id.uuid_v4()
  edit(runtime.cell, fn(core) {
    runtime_core.fifo_work_queue_acquire(core, address, acquire_id)
  })
  acquire_id
}

@target(javascript)
/// The same as `fifo_work_queue_acquire`, and the function also reports the consensus
/// outcome of the acquire.
///
/// `on_outcome` runs exactly one time. It gives `AcquiredItem` when this client
/// won the head. It gives `QueueEmpty` when the queue became empty before the
/// operation sequenced. An empty or rejected acquire emits no event.
/// It gives `AcquireIdInUse` if the id already holds an item. That rejection
/// changes no state. It gives `Aborted` when the document closes while the
/// acquire is still in flight. A detached channel resolves immediately.
pub fn fifo_work_queue_acquire_with_outcome(
  runtime: Runtime,
  address: String,
  on_outcome: fn(fifo_work_queue_kernel.AcquireOutcome) -> Nil,
) -> String {
  let acquire_id = id.uuid_v4()
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case
        runtime_core.fifo_work_queue_acquire_submit(core, address, acquire_id)
      {
        // The core refused the acquire, for example because the address
        // names another kernel. The runtime resolves the waiter at once and
        // changes nothing, because a client library must not panic.
        Error(_) -> {
          observe("acquire outcome", fn() {
            on_outcome(fifo_work_queue_kernel.Aborted)
          })
          acquire_id
        }
        Ok(#(core, events, outbound, immediate_outcome)) -> {
          cell_set(
            runtime.cell,
            State(..state, phase: Ready(core, resubmit_at)),
          )
          register_acquire_waiter(
            runtime.cell,
            address,
            acquire_id,
            on_outcome,
            immediate_outcome,
          )
          case resubmit_at {
            None -> queue_outbound(runtime.cell, outbound)
            Some(_) -> Nil
          }
          fan_out(
            runtime.cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          acquire_id
        }
      }
    Reconnecting(core) ->
      case
        runtime_core.fifo_work_queue_acquire_submit(core, address, acquire_id)
      {
        // The core refused the acquire, for example because the address
        // names another kernel. The runtime resolves the waiter at once and
        // changes nothing, because a client library must not panic.
        Error(_) -> {
          observe("acquire outcome", fn() {
            on_outcome(fifo_work_queue_kernel.Aborted)
          })
          acquire_id
        }
        Ok(#(core, events, _outbound, immediate_outcome)) -> {
          cell_set(runtime.cell, State(..state, phase: Reconnecting(core)))
          register_acquire_waiter(
            runtime.cell,
            address,
            acquire_id,
            on_outcome,
            immediate_outcome,
          )
          fan_out(
            runtime.cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          acquire_id
        }
      }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) -> {
      observe("acquire outcome", fn() {
        on_outcome(fifo_work_queue_kernel.Aborted)
      })
      acquire_id
    }
  }
}

@target(javascript)
/// Complete the held job `acquire_id` in the FIFO work queue at `address`.
pub fn fifo_work_queue_complete(
  runtime: Runtime,
  address: String,
  acquire_id: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.fifo_work_queue_complete(core, address, acquire_id)
  })
}

@target(javascript)
/// Release the held job `acquire_id` back to the FIFO work queue at
/// `address`.
pub fn fifo_work_queue_release(
  runtime: Runtime,
  address: String,
  acquire_id: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.fifo_work_queue_release(core, address, acquire_id)
  })
}

@target(javascript)
/// The number of items in the queue at `address`, which are the items that no
/// client acquired yet. The result is `Error(Nil)` when the address does not exist,
/// and when it does not name a FIFO work queue channel.
pub fn fifo_work_queue_size(
  runtime: Runtime,
  address: String,
) -> Result(Int, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.fifo_work_queue_size(_, address))
}

@target(javascript)
/// The values in the queue at `address`, which no client acquired yet, front
/// first.
pub fn fifo_work_queue_items(runtime: Runtime, address: String) -> List(Json) {
  read(runtime.cell, [], runtime_core.fifo_work_queue_items(_, address))
}

@target(javascript)
/// The jobs that clients hold at `address` now, keyed by acquire id and sorted
/// by that id.
pub fn fifo_work_queue_jobs(
  runtime: Runtime,
  address: String,
) -> List(#(String, fifo_work_queue_kernel.JobEntry)) {
  read(runtime.cell, [], runtime_core.fifo_work_queue_jobs(_, address))
}

@target(javascript)
/// Submit a json0 operation to the channel at `address`, optimistically.
pub fn submit_json_ot(
  runtime: Runtime,
  address: String,
  components: json_ot.Operation,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.submit_json_ot(core, address, components)
  })
}

@target(javascript)
/// The optimistic document of the json0 channel. The result is `Error(Nil)` when the
/// address does not exist, and when it does not name a json0 channel.
pub fn json_ot_view(
  runtime: Runtime,
  address: String,
) -> Result(json_ot.JsonValue, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.json_ot_view(_, address))
}

@target(javascript)
/// Submit a rich-text delta to the channel at `address`, optimistically.
pub fn submit_rich_text_ot(
  runtime: Runtime,
  address: String,
  delta: rich_text_ot.Delta,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.submit_rich_text_ot(core, address, delta)
  })
}

@target(javascript)
/// The optimistic document of the rich-text channel. The result is `Error(Nil)` when
/// the address does not exist, and when it does not name a rich-text
/// channel.
pub fn rich_text_ot_view(
  runtime: Runtime,
  address: String,
) -> Result(rich_text_ot.Document, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.rich_text_ot_view(_, address))
}

@target(javascript)
pub fn or_map_increment(
  runtime: Runtime,
  address: String,
  key: String,
  amount: Int,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.or_map_increment(core, address, key, amount)
  })
}

@target(javascript)
pub fn or_map_set(
  runtime: Runtime,
  address: String,
  key: String,
  value: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.or_map_set(
      core,
      address,
      key,
      value,
      transport_js.now_milliseconds(),
    )
  })
}

@target(javascript)
pub fn or_map_remove(runtime: Runtime, address: String, key: String) -> Nil {
  edit(runtime.cell, fn(core) { runtime_core.or_map_remove(core, address, key) })
}

@target(javascript)
pub fn or_map_add_member(
  runtime: Runtime,
  address: String,
  key: String,
  member: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.or_map_add_member(core, address, key, member)
  })
}

@target(javascript)
pub fn or_map_set_mv_register(
  runtime: Runtime,
  address: String,
  key: String,
  value: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.or_map_set_mv_register(core, address, key, value)
  })
}

@target(javascript)
pub fn or_map_remove_member(
  runtime: Runtime,
  address: String,
  key: String,
  member: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.or_map_remove_member(core, address, key, member)
  })
}

@target(javascript)
pub fn or_map_remove_key(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.or_map_remove(core, address, key)
  })
}

@target(javascript)
pub fn or_map_values(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(List(String), Nil) {
  read(runtime.cell, Error(Nil), runtime_core.or_map_values(_, address, key))
}

@target(javascript)
pub fn or_map_value(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(OrMapValue, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.or_map_value(_, address, key))
}

@target(javascript)
pub fn or_map_entries(
  runtime: Runtime,
  address: String,
) -> List(#(String, OrMapValue)) {
  read(runtime.cell, [], runtime_core.or_map_entries(_, address))
}

@target(javascript)
pub fn or_map_keys(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.or_map_keys(_, address))
}

@target(javascript)
pub fn or_set_add(runtime: Runtime, address: String, element: String) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.or_set_add(core, address, element)
  })
}

@target(javascript)
pub fn or_set_remove(
  runtime: Runtime,
  address: String,
  element: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.or_set_remove(core, address, element)
  })
}

@target(javascript)
pub fn or_set_contains(
  runtime: Runtime,
  address: String,
  element: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.or_set_contains(_, address, element))
}

@target(javascript)
pub fn or_set_values(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.or_set_values(_, address))
}

@target(javascript)
pub fn g_set_add(runtime: Runtime, address: String, element: String) -> Nil {
  edit(runtime.cell, fn(core) { runtime_core.g_set_add(core, address, element) })
}

@target(javascript)
pub fn g_set_contains(
  runtime: Runtime,
  address: String,
  element: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.g_set_contains(_, address, element))
}

@target(javascript)
pub fn g_set_values(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.g_set_values(_, address))
}

@target(javascript)
pub fn sequence_crdt_insert(
  runtime: Runtime,
  address: String,
  index: Int,
  value: Json,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.sequence_crdt_insert(core, address, index, value)
  })
}

@target(javascript)
pub fn sequence_crdt_delete(
  runtime: Runtime,
  address: String,
  index: Int,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.sequence_crdt_delete(core, address, index)
  })
}

@target(javascript)
pub fn sequence_crdt_move(
  runtime: Runtime,
  address: String,
  from_index: Int,
  to_index: Int,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.sequence_crdt_move(core, address, from_index, to_index)
  })
}

@target(javascript)
pub fn sequence_crdt_replace(
  runtime: Runtime,
  address: String,
  index: Int,
  value: Json,
) -> Result(Nil, String) {
  edit_sequence_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.sequence_crdt_replace(core, address, index, value)
  })
}

@target(javascript)
pub fn sequence_crdt_values(runtime: Runtime, address: String) -> List(Json) {
  read(runtime.cell, [], runtime_core.sequence_crdt_values(_, address))
}

@target(javascript)
pub fn sequence_crdt_length(runtime: Runtime, address: String) -> Int {
  read(runtime.cell, 0, runtime_core.sequence_crdt_length(_, address))
}

// ── TextCrdt ───────────────────────────────────────────────────────────────

@target(javascript)
/// Insert `value` at the optimistic grapheme `index`. An empty `value` at a
/// valid index changes nothing. The result is `Ok(Nil)`, and the runtime sends
/// no operation. See the module docs of `text_crdt_kernel`.
pub fn text_crdt_insert(
  runtime: Runtime,
  address: String,
  index: Int,
  value: String,
) -> Result(Nil, String) {
  edit_text_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.text_crdt_insert(core, address, index, value)
  })
}

@target(javascript)
/// Delete the graphemes in `[start, end)`. An empty range with valid bounds
/// changes nothing.
pub fn text_crdt_delete_range(
  runtime: Runtime,
  address: String,
  start: Int,
  end: Int,
) -> Result(Nil, String) {
  edit_text_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.text_crdt_delete_range(core, address, start, end)
  })
}

@target(javascript)
/// Replace the graphemes in `[start, end)` with `value`. Only an empty range
/// that you replace with `""` changes nothing.
pub fn text_crdt_replace_range(
  runtime: Runtime,
  address: String,
  start: Int,
  end: Int,
  value: String,
) -> Result(Nil, String) {
  edit_text_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.text_crdt_replace_range(core, address, start, end, value)
  })
}

@target(javascript)
/// Insert `value` at the end of the text. An empty `value` changes nothing.
pub fn text_crdt_append(
  runtime: Runtime,
  address: String,
  value: String,
) -> Result(Nil, String) {
  edit_text_crdt_with_result(runtime.cell, fn(core) {
    runtime_core.text_crdt_append(core, address, value)
  })
}

@target(javascript)
/// The current visible optimistic string of the text channel. The result is
/// `""` when the address does not exist, and when it does not name a text
/// channel.
pub fn text_crdt_value(runtime: Runtime, address: String) -> String {
  read(runtime.cell, "", runtime_core.text_crdt_value(_, address))
}

@target(javascript)
/// The current optimistic grapheme count of the text channel. The result is `0`
/// when the address does not exist, and when it does not name a text
/// channel.
pub fn text_crdt_length(runtime: Runtime, address: String) -> Int {
  read(runtime.cell, 0, runtime_core.text_crdt_length(_, address))
}

@target(javascript)
/// The graphemes in `[start, end)` of the optimistic string of the text
/// channel.
pub fn text_crdt_substring(
  runtime: Runtime,
  address: String,
  start: Int,
  end: Int,
) -> Result(String, String) {
  read(
    runtime.cell,
    Error("text_crdt_substring requires a ready document connection"),
    runtime_core.text_crdt_substring(_, address, start, end),
  )
}

@target(javascript)
/// Capture the immutable optimistic text for later anchor creation.
pub fn text_crdt_snapshot(
  runtime: Runtime,
  address: String,
) -> Result(text_crdt_kernel.TextCrdtSnapshot, String) {
  read(
    runtime.cell,
    Error("text_crdt_snapshot requires a ready document connection"),
    runtime_core.text_crdt_snapshot(_, address),
  )
}

@target(javascript)
/// Create a stable anchor at the gap at `index`. `bias` selects the adjacent
/// grapheme that the anchor binds to. `Before` binds it to the grapheme after
/// the gap, and `After` binds it to the grapheme before the gap.
pub fn text_crdt_anchor_at(
  runtime: Runtime,
  address: String,
  index: Int,
  bias: text_crdt_kernel.Bias,
) -> Result(text_crdt_kernel.TextCrdtAnchor, String) {
  read(
    runtime.cell,
    Error("text_crdt_anchor_at requires a ready document connection"),
    runtime_core.text_crdt_anchor_at(_, address, index, bias),
  )
}

@target(javascript)
/// Resolve an anchor to a current optimistic grapheme index.
pub fn text_crdt_resolve_anchor(
  runtime: Runtime,
  address: String,
  anchor: text_crdt_kernel.TextCrdtAnchor,
) -> Result(Int, String) {
  read(
    runtime.cell,
    Error("text_crdt_resolve_anchor requires a ready document connection"),
    runtime_core.text_crdt_resolve_anchor(_, address, anchor),
  )
}

@target(javascript)
/// An anchor at the start of the text. It always resolves to 0. The function is
/// pure. It needs no `Runtime` value and no address, because the anchor carries
/// no document state.
pub fn text_crdt_start_anchor() -> text_crdt_kernel.TextCrdtAnchor {
  runtime_core.text_crdt_start_anchor()
}

@target(javascript)
/// An anchor at the end of the text. It always resolves to the current grapheme
/// count, and it moves as the text becomes longer. The function is pure, the
/// same as `text_crdt_start_anchor`.
pub fn text_crdt_end_anchor() -> text_crdt_kernel.TextCrdtAnchor {
  runtime_core.text_crdt_end_anchor()
}

@target(javascript)
/// Encode an anchor as a self-describing JSON value, for example to send it
/// through presence for a shared cursor.
pub fn text_crdt_anchor_to_json(
  anchor: text_crdt_kernel.TextCrdtAnchor,
) -> Json {
  runtime_core.text_crdt_anchor_to_json(anchor)
}

@target(javascript)
/// Decode an anchor from a JSON string produced by `text_crdt_anchor_to_json`.
pub fn text_crdt_anchor_from_json(
  json_string: String,
) -> Result(text_crdt_kernel.TextCrdtAnchor, String) {
  runtime_core.text_crdt_anchor_from_json(json_string)
}

// ── SharedDirectory ─────────────────────────────────────────────────────────

@target(javascript)
pub fn create_directory(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitDirectory, "create_directory")
}

@target(javascript)
pub fn directory_set(
  runtime: Runtime,
  address: String,
  path: String,
  key: String,
  value: Json,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.directory_set(core, address, path, key, value)
  })
}

@target(javascript)
pub fn directory_delete(
  runtime: Runtime,
  address: String,
  path: String,
  key: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.directory_delete(core, address, path, key)
  })
}

@target(javascript)
pub fn directory_clear(runtime: Runtime, address: String, path: String) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.directory_clear(core, address, path)
  })
}

@target(javascript)
pub fn directory_create_subdirectory(
  runtime: Runtime,
  address: String,
  path: String,
  name: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.directory_create_subdirectory(core, address, path, name)
  })
}

@target(javascript)
pub fn directory_delete_subdirectory(
  runtime: Runtime,
  address: String,
  path: String,
  name: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.directory_delete_subdirectory(core, address, path, name)
  })
}

@target(javascript)
pub fn directory_get(
  runtime: Runtime,
  address: String,
  path: String,
  key: String,
) -> Result(Json, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.directory_get(
    _,
    address,
    path,
    key,
  ))
}

@target(javascript)
pub fn directory_entries(
  runtime: Runtime,
  address: String,
  path: String,
) -> List(#(String, Json)) {
  read(runtime.cell, [], runtime_core.directory_entries(_, address, path))
}

@target(javascript)
pub fn directory_subdirectories(
  runtime: Runtime,
  address: String,
  path: String,
) -> List(String) {
  read(runtime.cell, [], runtime_core.directory_subdirectories(_, address, path))
}

@target(javascript)
pub fn directory_has_subdirectory(
  runtime: Runtime,
  address: String,
  path: String,
  name: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.directory_has_subdirectory(
    _,
    address,
    path,
    name,
  ))
}

@target(javascript)
pub fn two_p_set_add(
  runtime: Runtime,
  address: String,
  element: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.two_p_set_add(core, address, element)
  })
}

@target(javascript)
pub fn two_p_set_remove(
  runtime: Runtime,
  address: String,
  element: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.two_p_set_remove(core, address, element)
  })
}

@target(javascript)
pub fn two_p_set_contains(
  runtime: Runtime,
  address: String,
  element: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.two_p_set_contains(_, address, element))
}

@target(javascript)
pub fn two_p_set_values(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.two_p_set_values(_, address))
}

@target(javascript)
pub fn register_map_write(
  runtime: Runtime,
  address: String,
  key: String,
  value: Json,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.register_map_write(core, address, key, value)
  })
}

@target(javascript)
pub fn register_map_read(
  runtime: Runtime,
  address: String,
  key: String,
  policy: ReadPolicy,
) -> Result(Json, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.register_map_read(
    _,
    address,
    key,
    policy,
  ))
}

@target(javascript)
pub fn register_map_versions(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(List(Json), Nil) {
  read(runtime.cell, Error(Nil), runtime_core.register_map_versions(
    _,
    address,
    key,
  ))
}

@target(javascript)
pub fn register_map_keys(runtime: Runtime, address: String) -> List(String) {
  read(runtime.cell, [], runtime_core.register_map_keys(_, address))
}

@target(javascript)
pub fn get_claim(
  runtime: Runtime,
  address: String,
  key: String,
) -> Result(Json, Nil) {
  read(runtime.cell, Error(Nil), runtime_core.get_claim(_, address, key))
}

@target(javascript)
pub fn has_claim(runtime: Runtime, address: String, key: String) -> Bool {
  read(runtime.cell, False, runtime_core.has_claim(_, address, key))
}

@target(javascript)
pub fn claim_once(
  runtime: Runtime,
  address: String,
  key: String,
  value: Json,
) -> ClaimSubmitReply {
  claim_submit(runtime.cell, address, key, fn(core) {
    runtime_core.claim_once(core, address, key, value)
  })
}

@target(javascript)
pub fn compare_and_set_claim(
  runtime: Runtime,
  address: String,
  key: String,
  value: Json,
) -> ClaimSubmitReply {
  claim_submit(runtime.cell, address, key, fn(core) {
    runtime_core.compare_and_set_claim(core, address, key, value)
  })
}

@target(javascript)
pub fn task_manager_volunteer(
  runtime: Runtime,
  address: String,
  task_id: String,
) -> task_manager_kernel.VolunteerOutcome {
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case runtime_core.task_manager_volunteer(core, address, task_id) {
        // The core refused the volunteer, for example because the address
        // names another kernel. The runtime reports no assignment and changes
        // nothing.
        Error(_) -> task_manager_kernel.DisconnectedBeforeAssignment
        Ok(#(core, events, outbound, outcome)) -> {
          cell_set(
            runtime.cell,
            State(..state, phase: Ready(core, resubmit_at)),
          )
          case resubmit_at {
            None -> queue_outbound(runtime.cell, outbound)
            Some(_) -> Nil
          }
          fan_out(
            runtime.cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          outcome
        }
      }
    Reconnecting(core) ->
      case runtime_core.task_manager_volunteer(core, address, task_id) {
        // The core refused the volunteer, for example because the address
        // names another kernel. The runtime reports no assignment and changes
        // nothing.
        Error(_) -> task_manager_kernel.DisconnectedBeforeAssignment
        Ok(#(core, events, _outbound, outcome)) -> {
          cell_set(runtime.cell, State(..state, phase: Reconnecting(core)))
          fan_out(
            runtime.cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          outcome
        }
      }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) ->
      task_manager_kernel.DisconnectedBeforeAssignment
  }
}

@target(javascript)
pub fn task_manager_abandon(
  runtime: Runtime,
  address: String,
  task_id: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.task_manager_abandon(core, address, task_id)
  })
}

@target(javascript)
pub fn task_manager_complete(
  runtime: Runtime,
  address: String,
  task_id: String,
) -> Result(Nil, String) {
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case runtime_core.task_manager_complete(core, address, task_id) {
        Error(runtime_core.TaskNotAssigned(_, task_id)) ->
          Error("task is not assigned: " <> task_id)
        Error(core_error) ->
          Error("complete_task failed: " <> string.inspect(core_error))
        Ok(#(core, events, outbound)) -> {
          cell_set(
            runtime.cell,
            State(..state, phase: Ready(core, resubmit_at)),
          )
          case resubmit_at {
            None -> queue_outbound(runtime.cell, outbound)
            Some(_) -> Nil
          }
          fan_out(
            runtime.cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
      }
    Reconnecting(core) ->
      case runtime_core.task_manager_complete(core, address, task_id) {
        Error(runtime_core.TaskNotAssigned(_, task_id)) ->
          Error("task is not assigned: " <> task_id)
        Error(core_error) ->
          Error("complete_task failed: " <> string.inspect(core_error))
        Ok(#(core, events, _outbound)) -> {
          cell_set(runtime.cell, State(..state, phase: Reconnecting(core)))
          fan_out(
            runtime.cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
      }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) ->
      Error("complete_task requires a ready document connection")
  }
}

@target(javascript)
pub fn task_manager_assigned(
  runtime: Runtime,
  address: String,
  task_id: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.task_manager_assigned(
    _,
    address,
    task_id,
  ))
}

@target(javascript)
pub fn task_manager_queued(
  runtime: Runtime,
  address: String,
  task_id: String,
) -> Bool {
  read(runtime.cell, False, runtime_core.task_manager_queued(
    _,
    address,
    task_id,
  ))
}

@target(javascript)
pub fn task_manager_queues(
  runtime: Runtime,
  address: String,
) -> List(#(String, List(Int))) {
  read(runtime.cell, [], runtime_core.task_manager_queues(_, address))
}

@target(javascript)
/// Create a new detached map channel. It is local only, until a caller stores
/// its handle into an attached map. The function returns the address that the
/// runtime generated.
pub fn create_map(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitMap, "create_map")
}

@target(javascript)
pub fn create_data_store(runtime: Runtime) -> Result(String, String) {
  let state = cell_get(runtime.cell)
  case state.phase, state.writable {
    Ready(core, resubmit_at), True -> {
      let store_id = id.uuid_v4()
      use core <- result.try(
        runtime_core.create_detached_data_store(core, store_id)
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Ready(core, resubmit_at)))
      Ok(store_id)
    }
    Ready(_, _), False ->
      Error("create_data_store requires a writable document connection")
    _, _ -> Error("create_data_store requires a ready document connection")
  }
}

@target(javascript)
pub fn try_set_alias(
  runtime: Runtime,
  store_id: String,
  alias: String,
) -> Promise(Result(container.AliasResult, String)) {
  let state = cell_get(runtime.cell)
  case state.phase, state.writable {
    Ready(core, resubmit_at), True ->
      case runtime_core.try_set_alias(core, store_id, alias) {
        Error(error) -> promise.resolve(Error(string.inspect(error)))
        Ok(#(_, _, Some(outcome))) -> promise.resolve(Ok(outcome))
        Ok(#(core, outbound, None)) -> {
          let #(pending, resolve) = promise.start()
          let key = #(store_id, alias)
          cell_set(
            runtime.cell,
            State(
              ..state,
              phase: Ready(core, resubmit_at),
              alias_waiters: dict.insert(
                state.alias_waiters,
                key,
                list.append(
                  dict.get(state.alias_waiters, key) |> result.unwrap([]),
                  [resolve],
                ),
              ),
            ),
          )
          case resubmit_at {
            None -> queue_outbound(runtime.cell, outbound)
            Some(_) -> Nil
          }
          pending
        }
      }
    Ready(_, _), False ->
      promise.resolve(Error(
        "try_set_alias requires a writable document connection",
      ))
    _, _ ->
      promise.resolve(Error(
        "try_set_alias requires a ready document connection",
      ))
  }
}

@target(javascript)
pub fn data_store_root(
  runtime: Runtime,
  store_id: String,
) -> Result(String, String) {
  let address = store_id <> "/root"
  read(
    runtime.cell,
    Error("data_store_root requires a ready document connection"),
    fn(core) {
      use _ <- result.try(
        runtime_core.require_channel_type(core, address, channel.MapChannel)
        |> result.map_error(string.inspect),
      )
      Ok(address)
    },
  )
}

@target(javascript)
pub fn create_map_in(
  runtime: Runtime,
  store_id: String,
) -> Result(String, String) {
  create_channel_in(runtime, store_id, channel.InitMap, "create_map_in")
}

@target(javascript)
pub fn create_tree(
  runtime: Runtime,
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
) -> Result(String, String) {
  create_tree_with_address(
    runtime,
    stored,
    initial_root,
    view,
    fn(core) { runtime_core.new_channel_address(core, id.uuid_v4()) },
    "create_tree",
  )
}

@target(javascript)
pub fn create_tree_in(
  runtime: Runtime,
  store_id: String,
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
) -> Result(String, String) {
  create_tree_with_address(
    runtime,
    stored,
    initial_root,
    view,
    fn(core) {
      runtime_core.new_channel_address_in(core, store_id, id.uuid_v4())
    },
    "create_tree_in",
  )
}

@target(javascript)
/// Create a new detached counter channel. The lifecycle is the same as for
/// `create_map`.
pub fn create_counter(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitCounter, "create_counter")
}

@target(javascript)
/// Create a new detached PN-counter channel. The lifecycle is the same as for
/// `create_map`.
pub fn create_pn_counter(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitPnCounter, "create_pn_counter")
}

@target(javascript)
/// Create a new detached grow-only counter channel. The lifecycle is the same
/// as for `create_map`.
pub fn create_g_counter(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitGCounter, "create_g_counter")
}

@target(javascript)
/// Create a detached LWW-register channel. The lifecycle is the same as for
/// `create_map`.
pub fn create_lww_register(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitLwwRegister, "create_lww_register")
}

@target(javascript)
/// Create a new detached PactMap channel, which is a consensus map. The
/// lifecycle is the same as for `create_map`.
pub fn create_pact_map(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitPactMap, "create_pact_map")
}

@target(javascript)
/// Create a new detached FifoWorkQueue channel. The lifecycle is
/// the same as for `create_map`.
pub fn create_fifo_work_queue(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitFifoWorkQueue, "create_fifo_work_queue")
}

@target(javascript)
pub fn create_or_map(
  runtime: Runtime,
  mode: OrMapMode,
) -> Result(String, String) {
  create_channel(runtime, channel.InitOrMap(mode), "create_or_map")
}

@target(javascript)
pub fn create_or_set(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitOrSet, "create_or_set")
}

@target(javascript)
pub fn create_g_set(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitGSet, "create_g_set")
}

@target(javascript)
pub fn create_sequence_crdt(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitSequenceCrdt, "create_sequence_crdt")
}

@target(javascript)
/// Create a new detached text channel. The lifecycle is the same as for
/// `create_map`.
pub fn create_text_crdt(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitTextCrdt, "create_text_crdt")
}

@target(javascript)
pub fn create_two_p_set(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitTwoPSet, "create_two_p_set")
}

@target(javascript)
pub fn create_register_map(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitRegisterMap, "create_register_map")
}

@target(javascript)
pub fn create_claims(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitClaims, "create_claims")
}

@target(javascript)
/// Create a new detached json0 channel. The lifecycle is the same as for
/// `create_map`.
pub fn create_json_ot(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitJsonOt, "create_json_ot")
}

@target(javascript)
/// Create a new detached rich-text channel. The lifecycle is the same as for
/// `create_map`.
pub fn create_rich_text_ot(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitRichTextOt, "create_rich_text_ot")
}

@target(javascript)
pub fn create_task_manager(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitTaskManager, "create_task_manager")
}

@target(javascript)
fn claim_submit(
  cell: Cell(State),
  address: String,
  key: String,
  operate: fn(runtime_core.Core) ->
    Result(runtime_core.ClaimSubmitResult, runtime_core.CoreError),
) -> ClaimSubmitReply {
  let state = cell_get(cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case operate(core) {
        Error(runtime_core.WrongChannelType(..)) -> WrongChannelType
        // The core refused the claim for a reason that is not a channel type
        // mismatch. The runtime reports the same refusal and changes nothing.
        Error(_) -> WrongChannelType
        Ok(runtime_core.ClaimAlreadyClaimed(current_value)) ->
          AlreadyClaimed(current_value)
        Ok(runtime_core.ClaimAlreadyPendingLocally) -> AlreadyPendingLocally
        Ok(runtime_core.ClaimPending(core, outbound, immediate_outcome)) -> {
          let #(promise_outcome, resolve_outcome) = promise.start()
          cell_set(cell, State(..state, phase: Ready(core, resubmit_at)))
          register_claim_waiter(
            cell,
            address,
            key,
            resolve_outcome,
            immediate_outcome,
          )
          case resubmit_at {
            None -> queue_outbound(cell, outbound)
            Some(_) -> Nil
          }
          Pending(promise_outcome)
        }
      }
    Reconnecting(core) ->
      case operate(core) {
        Error(runtime_core.WrongChannelType(..)) -> WrongChannelType
        // The core refused the claim for a reason that is not a channel type
        // mismatch. The runtime reports the same refusal and changes nothing.
        Error(_) -> WrongChannelType
        Ok(runtime_core.ClaimAlreadyClaimed(current_value)) ->
          AlreadyClaimed(current_value)
        Ok(runtime_core.ClaimAlreadyPendingLocally) -> AlreadyPendingLocally
        Ok(runtime_core.ClaimPending(core, _outbound, immediate_outcome)) -> {
          let #(promise_outcome, resolve_outcome) = promise.start()
          cell_set(cell, State(..state, phase: Reconnecting(core)))
          register_claim_waiter(
            cell,
            address,
            key,
            resolve_outcome,
            immediate_outcome,
          )
          Pending(promise_outcome)
        }
      }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) -> WrongChannelType
  }
}

@target(javascript)
fn create_channel(
  runtime: Runtime,
  init: channel.ChannelInit,
  verb: String,
) -> Result(String, String) {
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, resubmit_at) -> {
      use address <- result.try(
        runtime_core.new_channel_address(core, id.uuid_v4())
        |> result.map_error(string.inspect),
      )
      use core <- result.try(
        runtime_core.create_detached(core, address, init)
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Ready(core, resubmit_at)))
      Ok(address)
    }

    Reconnecting(core) -> {
      use address <- result.try(
        runtime_core.new_channel_address(core, id.uuid_v4())
        |> result.map_error(string.inspect),
      )
      use core <- result.try(
        runtime_core.create_detached(core, address, init)
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Reconnecting(core)))
      Ok(address)
    }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) ->
      Error(verb <> " requires a ready document connection")
  }
}

@target(javascript)
fn create_channel_in(
  runtime: Runtime,
  store_id: String,
  init: channel.ChannelInit,
  verb: String,
) -> Result(String, String) {
  let state = cell_get(runtime.cell)
  case state.phase, state.writable {
    Ready(core, resubmit_at), True -> {
      use address <- result.try(
        runtime_core.new_channel_address_in(core, store_id, id.uuid_v4())
        |> result.map_error(string.inspect),
      )
      use core <- result.try(
        runtime_core.create_detached(core, address, init)
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Ready(core, resubmit_at)))
      Ok(address)
    }
    Ready(_, _), False ->
      Error(verb <> " requires a writable document connection")
    _, _ -> Error(verb <> " requires a ready document connection")
  }
}

@target(javascript)
fn create_tree_with_address(
  runtime: Runtime,
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
  address: fn(runtime_core.Core) -> Result(String, runtime_core.CoreError),
  verb: String,
) -> Result(String, String) {
  use _ <- result.try(
    tree_schema.can_view(stored, view) |> result.map_error(string.inspect),
  )
  let state = cell_get(runtime.cell)
  case state.phase, state.writable {
    Ready(core, resubmit_at), True -> {
      use address <- result.try(
        address(core) |> result.map_error(string.inspect),
      )
      use compressor <- result.try(
        core.compressor
        |> option.to_result(verb <> " requires a document compressor"),
      )
      use #(compressor, generated) <- result.try(
        fluid_ids.generate(compressor) |> result.map_error(string.inspect),
      )
      use view_id <- result.try(
        fluid_ids.decompress(compressor, generated)
        |> result.map_error(string.inspect),
      )
      use #(core, events) <- result.try(
        runtime_core.create_detached_tree_with_events(
          runtime_core.Core(..core, compressor: Some(compressor)),
          address,
          stored,
          initial_root,
          view_id,
        )
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Ready(core, resubmit_at)))
      fan_out(
        runtime.cell,
        state.subscribers,
        state.tree_commit_subscribers,
        events,
      )
      Ok(address)
    }
    Ready(_, _), False ->
      Error(verb <> " requires a writable document connection")
    _, _ -> Error(verb <> " requires a ready document connection")
  }
}

@target(javascript)
/// Whether a channel exists at `address`, attached or detached. A caller can
/// retry after an error, because an attach from another client can still be in
/// flight.
pub fn resolve_address(
  runtime: Runtime,
  address: String,
) -> Result(Nil, String) {
  case read(runtime.cell, False, runtime_core.has_channel(_, address)) {
    True -> Ok(Nil)
    False ->
      Error(
        "unresolved handle: no channel at address "
        <> address
        <> " (a foreign attach may still be in flight; retry)",
      )
  }
}

@target(javascript)
pub fn resolve_handle_address(
  runtime: Runtime,
  value: Json,
) -> Result(String, String) {
  read(
    runtime.cell,
    Error("resolve requires a ready document connection"),
    fn(core) {
      runtime_core.resolve_handle_address(core, value)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn resolve_typed_handle(
  runtime: Runtime,
  value: Json,
  expected: channel.ChannelType,
) -> Result(String, String) {
  read(
    runtime.cell,
    Error("resolve requires a ready document connection"),
    fn(core) {
      runtime_core.resolve_typed_handle(core, value, expected)
      |> result.map_error(runtime_core.typed_resolution_error)
    },
  )
}

@target(javascript)
@internal
pub fn owns_live_tree(runtime: Runtime, tree: tree_api.Tree(a)) -> Bool {
  read(runtime.cell, False, fn(core) {
    runtime_core.owns_live_tree(
      core,
      tree_api.channel_address(tree),
      tree_api.owner_token(tree),
    )
  })
}

@target(javascript)
pub fn resolve_root(runtime: Runtime) -> Result(String, String) {
  read(
    runtime.cell,
    Error("resolve_root requires a ready document connection"),
    fn(core) {
      runtime_core.root_channel_address(core)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn resolve_tree(
  runtime: Runtime,
  value: Json,
  view: tree_schema.ViewSchema,
) -> Result(String, String) {
  read(
    runtime.cell,
    Error("resolve_tree requires a ready document connection"),
    fn(core) {
      runtime_core.resolve_tree(core, value, view)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn open_tree(runtime: Runtime, value: Json) -> Result(String, String) {
  read(
    runtime.cell,
    Error("open_tree requires a ready document connection"),
    fn(core) {
      runtime_core.open_tree(core, value)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_compatibility(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(tree_schema.Compatibility, String) {
  tree_compatibility_on(runtime, address, tree_types.DocumentCheckout, view)
}

@target(javascript)
pub fn tree_compatibility_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(tree_schema.Compatibility, String) {
  read(
    runtime.cell,
    Error("tree compatibility requires a ready document connection"),
    fn(core) {
      runtime_core.tree_compatibility_on(core, address, selector, view)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_history_evidence(
  runtime: Runtime,
  address: String,
) -> Result(Json, String) {
  read(
    runtime.cell,
    Error("tree history evidence requires a ready document connection"),
    fn(core) {
      runtime_core.tree_history_evidence(core, address)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
@internal
pub fn pending_summary_evidence(runtime: Runtime) -> Result(Json, String) {
  read(
    runtime.cell,
    Error("summary evidence requires a ready document connection"),
    fn(core) {
      runtime_core.pending_summary_evidence(core)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
/// Read a tree in the checked document core. This is not a typed tree facade.
pub fn tree_read(
  runtime: Runtime,
  address: String,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_read(core, address, path)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_retained_snapshot(
  runtime: Runtime,
  address: String,
) -> Result(runtime_core.TreeRetainedSnapshot, String) {
  read(
    runtime.cell,
    Error("tree retained snapshot requires a ready document connection"),
    fn(core) {
      runtime_core.tree_retained_snapshot(core, address)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_read_view(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  tree_read_view_on(runtime, address, tree_types.DocumentCheckout, view, path)
}

@target(javascript)
pub fn tree_read_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_read_view_on(core, address, selector, view, path)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_node_reference_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(forest.NodeRef), String) {
  read(
    runtime.cell,
    Error("tree node reference requires a ready document connection"),
    fn(core) {
      runtime_core.tree_node_reference_view_on(
        core,
        address,
        selector,
        view,
        path,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_node_read_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  relative_path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree node read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_node_read_view_on(
        core,
        address,
        selector,
        view,
        reference,
        relative_path,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_node_child_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  relative_path: tree_types.FieldPath,
) -> Result(Option(forest.NodeRef), String) {
  read(
    runtime.cell,
    Error("tree node child requires a ready document connection"),
    fn(core) {
      runtime_core.tree_node_child_view_on(
        core,
        address,
        selector,
        view,
        reference,
        relative_path,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_node_array_references_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
) -> Result(List(forest.NodeRef), String) {
  read(
    runtime.cell,
    Error("tree node array read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_node_array_references_view_on(
        core,
        address,
        selector,
        view,
        reference,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_node_map_entries_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  read(
    runtime.cell,
    Error("tree node map read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_node_map_entries_view_on(
        core,
        address,
        selector,
        view,
        reference,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_map_get(
  runtime: Runtime,
  address: String,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree map read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_map_get(core, address, path, key)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_map_get_view(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), String) {
  tree_map_get_view_on(
    runtime,
    address,
    tree_types.DocumentCheckout,
    view,
    path,
    key,
  )
}

@target(javascript)
pub fn tree_map_get_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree map read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_map_get_view_on(
        core,
        address,
        selector,
        view,
        path,
        key,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_map_entries(
  runtime: Runtime,
  address: String,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  read(
    runtime.cell,
    Error("tree map read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_map_entries(core, address, path)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_array_get(
  runtime: Runtime,
  address: String,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree array read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_array_get(core, address, path, index)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_array_get_view(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), String) {
  tree_array_get_view_on(
    runtime,
    address,
    tree_types.DocumentCheckout,
    view,
    path,
    index,
  )
}

@target(javascript)
pub fn tree_array_get_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree array read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_array_get_view_on(
        core,
        address,
        selector,
        view,
        path,
        index,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_array_values(
  runtime: Runtime,
  address: String,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree array read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_array_values(core, address, path)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_array_values_view(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), String) {
  tree_array_values_view_on(
    runtime,
    address,
    tree_types.DocumentCheckout,
    view,
    path,
  )
}

@target(javascript)
pub fn tree_array_values_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), String) {
  read(
    runtime.cell,
    Error("tree array read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_array_values_view_on(
        core,
        address,
        selector,
        view,
        path,
      )
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_map_entries_view(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  tree_map_entries_view_on(
    runtime,
    address,
    tree_types.DocumentCheckout,
    view,
    path,
  )
}

@target(javascript)
pub fn tree_map_entries_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  read(
    runtime.cell,
    Error("tree map read requires a ready document connection"),
    fn(core) {
      runtime_core.tree_map_entries_view_on(core, address, selector, view, path)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn tree_fork(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(tree_types.CheckoutSelector, String) {
  let state = cell_get(runtime.cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None -> {
      use #(core, id) <- result.try(
        runtime_core.fork_tree(core, address, selector, view)
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Ready(core, None)))
      Ok(tree_types.LocalCheckout(id))
    }
    SuspendedPendingTree(_, reason), _ -> Error(reason)
    _, _ -> Error("tree fork requires a ready document connection")
  }
}

@target(javascript)
pub fn tree_rebase_onto(
  runtime: Runtime,
  address: String,
  source: tree_types.CheckoutSelector,
  target: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  let state = cell_get(runtime.cell)
  use _ <- result.try(require_no_tree_delivery(state, address))
  case state.phase, state.bootstrap {
    Ready(core, None), None -> {
      use #(core, events) <- result.try(
        runtime_core.rebase_tree_onto(core, address, source, target)
        |> result.map_error(string.inspect),
      )
      cell_set(runtime.cell, State(..state, phase: Ready(core, None)))
      prime_scoped_tree_commit_deliveries(runtime.cell, events)
      fan_out_scoped(
        runtime.cell,
        state.subscribers,
        state.tree_commit_subscribers,
        events,
      )
      Ok(Nil)
    }
    SuspendedPendingTree(_, reason), _ -> Error(reason)
    _, _ -> Error("tree rebase requires a ready document connection")
  }
}

@target(javascript)
pub fn tree_merge(
  runtime: Runtime,
  address: String,
  target: tree_types.CheckoutSelector,
  source: tree_types.CheckoutSelector,
  dispose_source: Bool,
) -> Result(Nil, String) {
  let state = cell_get(runtime.cell)
  use _ <- result.try(require_no_tree_delivery(state, address))
  case state.phase, state.bootstrap {
    Ready(core, None), None -> {
      use #(core, events, outbound) <- result.try(
        runtime_core.merge_tree(core, address, target, source, dispose_source)
        |> result.map_error(string.inspect),
      )
      let state = State(..state, phase: Ready(core, None))
      let #(state, disposals) = case dispose_source {
        False -> #(state, [])
        True -> remove_tree_scope(state, address, source)
      }
      cell_set(runtime.cell, state)
      prime_scoped_tree_commit_deliveries(runtime.cell, events)
      prime_selector_deliveries(runtime.cell, events, source)
      queue_outbound(runtime.cell, outbound)
      notify_tree_revertible_disposals(disposals)
      use _ <- result.try(case cell_get(runtime.cell).phase {
        Ready(_, _) | Reconnecting(_) -> Ok(Nil)
        Failed(reason) | SuspendedPendingTree(_, reason) -> Error(reason)
        Connecting -> Error("tree merge requires a ready document connection")
      })
      fan_out_scoped(
        runtime.cell,
        state.subscribers,
        state.tree_commit_subscribers,
        events,
      )
      release_selector_deliveries(runtime.cell, events, source)
      Ok(Nil)
    }
    SuspendedPendingTree(_, reason), _ -> Error(reason)
    _, _ -> Error("tree merge requires a ready document connection")
  }
}

@target(javascript)
pub fn tree_branch_status(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> tree_types.TreeBranchStatus {
  case selector, core_from_phase(cell_get(runtime.cell).phase) {
    tree_types.DocumentCheckout, _ -> tree_types.DocumentBranch
    tree_types.LocalCheckout(_), Some(core) ->
      case runtime_core.tree_branch_status(core, address, selector) {
        runtime_core.DocumentBranch -> tree_types.DocumentBranch
        runtime_core.BranchValid -> tree_types.BranchValid
        runtime_core.BranchDisposed -> tree_types.BranchDisposed
      }
    tree_types.LocalCheckout(_), None -> tree_types.BranchDisposed
  }
}

@target(javascript)
pub fn tree_dispose_branch(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  let state = cell_get(runtime.cell)
  use core <- result.try(
    core_from_phase(state.phase)
    |> option.to_result("tree branch is disposed"),
  )
  use core <- result.try(
    runtime_core.dispose_tree_branch(core, address, selector)
    |> result.map_error(string.inspect),
  )
  let state =
    State(..state, phase: phase_with_core(state.phase, core))
    |> remove_tree_scope(address, selector)
  cell_set(runtime.cell, state.0)
  notify_tree_revertible_disposals(state.1)
  Ok(Nil)
}

@target(javascript)
fn remove_tree_scope(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> #(State, List(TreeRevertibleDisposal)) {
  let #(retained_disposals, removed_disposals) =
    list.partition(state.tree_revertible_disposals, fn(disposal) {
      let revertible = disposal.revertible
      revertible.address != address || revertible.selector != selector
    })
  #(
    State(
      ..state,
      subscribers: list.filter(state.subscribers, fn(subscriber) {
        subscriber.address != address || subscriber.selector != selector
      }),
      tree_commit_subscribers: list.filter(
        state.tree_commit_subscribers,
        fn(subscriber) {
          subscriber.address != address || subscriber.selector != selector
        },
      ),
      tree_commit_settlements: dict.filter(
        state.tree_commit_settlements,
        fn(key, _) { key.0 != address || key.1 != selector },
      ),
      tree_commit_deliveries: dict.filter(
        state.tree_commit_deliveries,
        fn(key, _) { key.0 != address || key.1 != selector },
      ),
      tree_revertible_disposals: retained_disposals,
    ),
    removed_disposals,
  )
}

@target(javascript)
/// Submit one tree edit through the document transport.
pub fn tree_edit(
  runtime: Runtime,
  address: String,
  edit: tree_types.Edit,
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case runtime_core.submit_tree_edits(core, address, [edit]) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          prime_tree_commit_deliveries(cell, events)
          queue_outbound(cell, outbound)
          case cell_get(cell).phase {
            Ready(_, _) | Reconnecting(_) -> {
              fan_out(
                cell,
                state.subscribers,
                state.tree_commit_subscribers,
                events,
              )
              Ok(Nil)
            }
            Failed(reason) -> Error(reason)
            SuspendedPendingTree(_, reason) -> Error(reason)
            Connecting ->
              Error("tree edit requires a ready document connection")
          }
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree edit requires a ready document connection")
    Ready(_, Some(_)), _ | Reconnecting(_), _ ->
      Error("tree edit requires a ready document connection")
    SuspendedPendingTree(_, reason), _ -> Error(reason)
  }
}

@target(javascript)
pub fn tree_edit_view(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  edit: tree_types.Edit,
) -> Result(Nil, String) {
  tree_edit_view_on(runtime, address, tree_types.DocumentCheckout, view, edit)
}

@target(javascript)
pub fn tree_edit_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  edit: tree_types.Edit,
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case
        runtime_core.submit_tree_edits_view_on(core, address, selector, view, [
          edit,
        ])
      {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          prime_scoped_tree_commit_deliveries(cell, events)
          queue_outbound(cell, outbound)
          case cell_get(cell).phase {
            Ready(_, _) | Reconnecting(_) -> {
              fan_out_scoped(
                cell,
                state.subscribers,
                state.tree_commit_subscribers,
                events,
              )
              Ok(Nil)
            }

            Failed(reason) -> Error(reason)
            SuspendedPendingTree(_, reason) -> Error(reason)
            Connecting ->
              Error("tree edit requires a ready document connection")
          }
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree edit requires a ready document connection")
    Ready(_, Some(_)), _ | Reconnecting(_), _ ->
      Error("tree edit requires a ready document connection")
    SuspendedPendingTree(_, reason), _ -> Error(reason)
  }
}

@target(javascript)
pub fn tree_node_edit_view_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  edit: node.Edit,
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case
        runtime_core.submit_tree_node_edit_view_on(
          core,
          address,
          selector,
          view,
          reference,
          edit,
        )
      {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          prime_scoped_tree_commit_deliveries(cell, events)
          queue_outbound(cell, outbound)
          case cell_get(cell).phase {
            Ready(_, _) | Reconnecting(_) -> {
              fan_out_scoped(
                cell,
                state.subscribers,
                state.tree_commit_subscribers,
                events,
              )
              Ok(Nil)
            }
            Failed(reason) -> Error(reason)
            SuspendedPendingTree(_, reason) -> Error(reason)
            Connecting ->
              Error("tree node edit requires a ready document connection")
          }
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree node edit requires a ready document connection")
    Ready(_, Some(_)), _ | Reconnecting(_), _ ->
      Error("tree node edit requires a ready document connection")
    SuspendedPendingTree(_, reason), _ -> Error(reason)
  }
}

@target(javascript)
@internal
pub fn create_live_tree(
  runtime: Runtime,
  store: Option(String),
  compiled: tree_builder.Compiled(a),
  initial: a,
) -> Result(tree_api.Tree(a), tree_error.Error) {
  use root <- result.try(
    tree_builder.encode_new(compiled, initial)
    |> result.map_error(tree_error.InvalidValue),
  )
  let state = cell_get(runtime.cell)
  use _ <- result.try(case state.closed {
    True -> Error(tree_error.ClosedRuntime)
    False -> Ok(Nil)
  })
  use _ <- result.try(
    case
      dict.size(state.tree_commit_deliveries) > 0
      || !list.is_empty(state.tree_change_deliveries)
    {
      True -> Error(tree_error.ReentrantEdit)
      False -> Ok(Nil)
    },
  )
  use core <- result.try(case state.phase, state.writable, state.bootstrap {
    Ready(core, None), True, None -> Ok(core)
    Failed(reason), _, _ -> Error(tree_error.TransportFailed(reason))
    _, _, _ -> Error(tree_error.NotReady)
  })
  use _ <- result.try(case core.active_tree_transaction {
    None -> Ok(Nil)
    Some(_) ->
      Error(tree_error.TransactionConflict(
        "Tree creation is not allowed during a transaction",
      ))
  })
  let core = case core.live_namespace {
    None -> runtime_core.Core(..core, live_namespace: Some(id.uuid_v4()))
    Some(_) -> core
  }
  use #(core, address, token, events) <- result.try(
    runtime_core.create_live_tree(
      core,
      store,
      id.uuid_v4(),
      tree_builder.stored(compiled),
      root,
      tree_builder.view(compiled),
    ),
  )
  cell_set(runtime.cell, State(..state, phase: Ready(core, None)))
  prime_tree_commit_deliveries(runtime.cell, events)
  fan_out(
    runtime.cell,
    state.subscribers,
    state.tree_commit_subscribers,
    events,
  )
  Ok(bound_tree(runtime, address, compiled, token))
}

@target(javascript)
@internal
pub fn open_live_tree(
  runtime: Runtime,
  marker: Option(Json),
  compiled: tree_builder.Compiled(a),
  inspect: Bool,
) -> Result(tree_api.Tree(a), tree_error.Error) {
  let state = cell_get(runtime.cell)
  use _ <- result.try(case state.closed {
    True -> Error(tree_error.ClosedRuntime)
    False -> Ok(Nil)
  })
  use #(core, install) <- result.try(case state.phase {
    Ready(core, checkpoint) -> Ok(#(core, Ready(_, checkpoint)))
    Reconnecting(core) -> Ok(#(core, Reconnecting))
    SuspendedPendingTree(core, reason) ->
      Ok(#(core, SuspendedPendingTree(_, reason)))
    Connecting -> Error(tree_error.NotReady)
    Failed(reason) -> Error(tree_error.TransportFailed(reason))
  })
  let core = case core.live_namespace {
    None -> runtime_core.Core(..core, live_namespace: Some(id.uuid_v4()))
    Some(_) -> core
  }
  use #(core, address, token) <- result.try(runtime_core.open_live_tree(
    core,
    marker,
    tree_builder.view(compiled),
    inspect,
  ))
  cell_set(runtime.cell, State(..state, phase: install(core)))
  Ok(bound_tree(runtime, address, compiled, token))
}

@target(javascript)
@internal
pub fn bound_tree(
  runtime: Runtime,
  address: String,
  compiled: tree_builder.Compiled(a),
  token: tree_live.ViewToken,
) -> tree_api.Tree(a) {
  tree_api.from_bound(
    compiled,
    tree_backend(runtime, address, tree_builder.view(compiled), token),
    token,
  )
}

@target(javascript)
fn tree_backend(
  connection: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  token: tree_live.ViewToken,
) -> tree_api.Backend {
  let selector = tree_live.checkout(token)
  tree_api.Backend(
    address: address,
    request: fn(request) {
      live_request(connection, address, selector, view, request)
    },
    subscribe: fn(handler) {
      subscribe_live_commits(
        connection,
        address,
        selector,
        view,
        token,
        fn(event) {
          let identity = fn(revertible) {
            #(
              tree_revertible_id(revertible),
              tree_revertible_revision(revertible),
            )
          }
          handler(tree_api.from_commit(
            tree_backend(connection, address, view, token),
            event.kind,
            event.local,
            option.map(event.get_revertible, fn(_) {
              fn(on_disposed) {
                tree_get_revertible(event, fn(value) {
                  on_disposed(identity(value))
                })
                |> result.map(identity)
              }
            }),
            event.on_settled,
          ))
        },
      )
    },
    changes: fn(handler) {
      subscribe_live_changes(
        connection,
        address,
        selector,
        view,
        token,
        fn(event) { handler(tree_api.from_change(event)) },
      )
    },
    rebind: fn(token) { tree_backend(connection, address, view, token) },
  )
}

@target(javascript)
@internal
pub fn live_request(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  request: tree_live.Request,
) -> Result(tree_live.Response, tree_error.Error) {
  let state = cell_get(runtime.cell)
  let writes = tree_live.writes(request)
  use _ <- result.try(case state.closed {
    True -> Error(tree_error.ClosedRuntime)
    False -> Ok(Nil)
  })
  use _ <- result.try(case writes {
    True ->
      require_no_tree_delivery(state, address)
      |> result.map_error(fn(_) { tree_error.ReentrantEdit })
    False -> Ok(Nil)
  })
  use core <- result.try(case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      Ok(core)
    Connecting -> Error(tree_error.NotReady)
    Failed(reason) -> Error(tree_error.TransportFailed(reason))
  })
  let core = case core.live_namespace {
    None -> runtime_core.Core(..core, live_namespace: Some(id.uuid_v4()))
    Some(_) -> core
  }
  let writable = case state.phase, state.bootstrap {
    Ready(_, None), None -> True
    _, _ -> False
  }
  let aborting = case request {
    tree_live.Abort(_) -> True
    _ -> False
  }
  use _ <- result.try(case writes && !writable && !aborting {
    True -> Error(tree_error.NotReady)
    False -> Ok(Nil)
  })
  use #(core, response, events, outbound) <- result.try(
    runtime_core.live_request(core, address, selector, view, request),
  )
  use phase <- result.try(case state.phase {
    Ready(_, marker) -> Ok(Ready(core, marker))
    Reconnecting(_) -> Ok(Reconnecting(core))
    SuspendedPendingTree(_, reason) -> Ok(SuspendedPendingTree(core, reason))
    Connecting | Failed(_) ->
      Error(tree_error.RuntimeFailure("Typed tree has no current core"))
  })
  let subscribers = case request {
    tree_live.Close(token) ->
      list.filter(state.tree_commit_subscribers, fn(subscriber) {
        subscriber.typed_view != Some(token)
      })
    _ -> state.tree_commit_subscribers
  }
  let state = State(..state, phase: phase, tree_commit_subscribers: subscribers)
  let #(state, disposals) = case request {
    tree_live.Close(token) ->
      case tree_live.checkout(token) {
        tree_types.DocumentCheckout -> #(state, [])
        tree_types.LocalCheckout(_) ->
          remove_tree_scope(state, address, selector)
      }
    tree_live.Merge(_, source, True) ->
      remove_tree_scope(state, address, tree_live.checkout(source))
    tree_live.DisposeRevertible(id) | tree_live.Revert(id, True) ->
      take_tree_revertible_disposals(state, address, selector, id)
    _ -> #(state, [])
  }
  cell_set(runtime.cell, state)
  prime_scoped_tree_commit_deliveries(runtime.cell, events)
  queue_outbound(runtime.cell, outbound)
  notify_tree_revertible_disposals(disposals)
  use _ <- result.try(case cell_get(runtime.cell).phase {
    Failed(reason) -> Error(tree_error.TransportFailed(reason))
    SuspendedPendingTree(_, reason) if writes ->
      Error(tree_error.TransportFailed(reason))
    _ -> Ok(Nil)
  })
  fan_out_scoped(runtime.cell, state.subscribers, subscribers, events)
  Ok(response)
}

@target(javascript)
@internal
pub fn subscribe_live_commits(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  token: tree_live.ViewToken,
  handler: fn(TreeCommitEvent) -> Nil,
) -> Result(fn() -> Nil, tree_error.Error) {
  subscribe_live_tree(
    runtime,
    address,
    selector,
    view,
    token,
    CommitHandler(handler),
  )
}

@target(javascript)
@internal
pub fn subscribe_live_changes(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  token: tree_live.ViewToken,
  handler: fn(tree_kernel.TreeEvent) -> Nil,
) -> Result(fn() -> Nil, tree_error.Error) {
  subscribe_live_tree(
    runtime,
    address,
    selector,
    view,
    token,
    ChangeHandler(handler),
  )
}

@target(javascript)
fn subscribe_live_tree(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  token: tree_live.ViewToken,
  handler: TreeSubscriptionHandler,
) -> Result(fn() -> Nil, tree_error.Error) {
  use _ <- result.try(live_request(
    runtime,
    address,
    selector,
    view,
    tree_live.RootRead(token),
  ))
  let state = cell_get(runtime.cell)
  let id = id.uuid_v4()
  cell_set(
    runtime.cell,
    State(..state, tree_commit_subscribers: [
      TreeCommitSubscriber(id, address, selector, handler, Some(token)),
      ..state.tree_commit_subscribers
    ]),
  )
  let subscription = SubscriptionToken(runtime, id)
  Ok(fn() { unsubscribe(subscription) })
}

@target(javascript)
pub fn begin_tree_transaction(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
  constraints: List(tree_types.FieldPath),
) -> Result(Nil, String) {
  begin_tree_transaction_on(
    runtime,
    address,
    tree_types.DocumentCheckout,
    view,
    constraints,
  )
}

@target(javascript)
pub fn begin_tree_transaction_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  constraints: List(tree_types.FieldPath),
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  use _ <- result.try(require_no_tree_delivery(state, address))
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case
        runtime_core.begin_tree_transaction_on(
          core,
          address,
          selector,
          view,
          constraints,
        )
      {
        Error(error) -> Error(string.inspect(error))
        Ok(core) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          Ok(Nil)
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree transaction requires a ready document connection")
    Ready(_, Some(_)), _ | Reconnecting(_), _ ->
      Error("tree transaction requires a ready document connection")
    SuspendedPendingTree(_, reason), _ -> Error(reason)
  }
}

@target(javascript)
pub fn commit_tree_transaction(
  runtime: Runtime,
  address: String,
) -> Result(Nil, String) {
  commit_tree_transaction_on(runtime, address, tree_types.DocumentCheckout)
}

@target(javascript)
pub fn commit_tree_transaction_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case runtime_core.commit_tree_transaction_on(core, address, selector) {
        Error(error) ->
          case runtime_core.abort_tree_transaction_on(core, address, selector) {
            Ok(#(core, _)) -> {
              cell_set(cell, State(..state, phase: Ready(core, None)))
              Error(string.inspect(error))
            }
            Error(abort_error) ->
              Error(
                string.inspect(error)
                <> "; transaction abort failed: "
                <> string.inspect(abort_error),
              )
          }
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          prime_scoped_tree_commit_deliveries(cell, events)
          queue_outbound(cell, outbound)
          case cell_get(cell).phase {
            Ready(_, _) | Reconnecting(_) -> {
              fan_out_scoped(
                cell,
                state.subscribers,
                state.tree_commit_subscribers,
                events,
              )
              Ok(Nil)
            }
            Failed(reason) -> Error(reason)
            SuspendedPendingTree(_, reason) -> Error(reason)
            Connecting ->
              Error("tree transaction requires a ready document connection")
          }
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree transaction requires a ready document connection")
    Ready(_, Some(_)), _ ->
      Error("tree transaction requires a ready document connection")
    Reconnecting(core), _ ->
      case runtime_core.abort_tree_transaction_on(core, address, selector) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, _)) -> {
          cell_set(cell, State(..state, phase: Reconnecting(core)))
          Error("tree transaction requires a ready document connection")
        }
      }
    SuspendedPendingTree(core, reason), _ ->
      case runtime_core.abort_tree_transaction_on(core, address, selector) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, _)) -> {
          cell_set(
            cell,
            State(..state, phase: SuspendedPendingTree(core, reason)),
          )
          Error(reason)
        }
      }
  }
}

@target(javascript)
pub fn abort_tree_transaction(
  runtime: Runtime,
  address: String,
) -> Result(Nil, String) {
  abort_tree_transaction_on(runtime, address, tree_types.DocumentCheckout)
}

@target(javascript)
pub fn abort_tree_transaction_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case runtime_core.abort_tree_transaction_on(core, address, selector) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, events)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          case cell_get(cell).phase {
            Ready(_, _) | Reconnecting(_) -> {
              fan_out_scoped(
                cell,
                state.subscribers,
                state.tree_commit_subscribers,
                events,
              )
              Ok(Nil)
            }
            Failed(reason) -> Error(reason)
            SuspendedPendingTree(_, reason) -> Error(reason)
            Connecting ->
              Error("tree transaction requires a ready document connection")
          }
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree transaction requires a ready document connection")
    Ready(_, Some(_)), _ ->
      Error("tree transaction requires a ready document connection")
    Reconnecting(core), _ ->
      case runtime_core.abort_tree_transaction_on(core, address, selector) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, _)) -> {
          cell_set(cell, State(..state, phase: Reconnecting(core)))
          Ok(Nil)
        }
      }
    SuspendedPendingTree(core, reason), _ ->
      case runtime_core.abort_tree_transaction_on(core, address, selector) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, _)) -> {
          cell_set(
            cell,
            State(..state, phase: SuspendedPendingTree(core, reason)),
          )
          Ok(Nil)
        }
      }
  }
}

@target(javascript)
pub fn tree_upgrade_schema(
  runtime: Runtime,
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(Nil, String) {
  tree_upgrade_schema_on(runtime, address, tree_types.DocumentCheckout, view)
}

@target(javascript)
pub fn tree_upgrade_schema_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(Nil, String) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase, state.bootstrap {
    Ready(core, None), None ->
      case runtime_core.submit_tree_upgrade_on(core, address, selector, view) {
        Error(error) -> Error(string.inspect(error))
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          prime_scoped_tree_commit_deliveries(cell, events)
          queue_outbound(cell, outbound)
          case cell_get(cell).phase {
            Ready(_, _) | Reconnecting(_) -> {
              fan_out_scoped(
                cell,
                state.subscribers,
                state.tree_commit_subscribers,
                events,
              )
              Ok(Nil)
            }
            Failed(reason) -> Error(reason)
            SuspendedPendingTree(_, reason) -> Error(reason)
            Connecting ->
              Error("tree upgrade requires a ready document connection")
          }
        }
      }
    Ready(_, None), Some(_) | Connecting, _ | Failed(_), _ ->
      Error("tree upgrade requires a ready document connection")
    Ready(_, Some(_)), _ | Reconnecting(_), _ ->
      Error("tree upgrade requires a ready document connection")
    SuspendedPendingTree(_, reason), _ -> Error(reason)
  }
}

@target(javascript)
pub fn bind_handle(
  runtime: Runtime,
  source: Json,
  value: Json,
) -> Result(Json, String) {
  read(
    runtime.cell,
    Error("handle binding requires a ready document connection"),
    fn(core) {
      runtime_core.bind_handle(core, source, value)
      |> result.map_error(string.inspect)
    },
  )
}

@target(javascript)
pub fn resolve_sequence_crdt(
  runtime: Runtime,
  address: String,
) -> Result(Nil, String) {
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      case
        runtime_core.require_channel_type(
          core,
          address,
          channel.SequenceCrdtChannel,
        )
      {
        Ok(Nil) -> Ok(Nil)
        Error(error) -> Error(string.inspect(error))
      }
    Connecting | Failed(_) ->
      Error("resolve_sequence_crdt requires a ready document connection")
  }
}

@target(javascript)
pub fn resolve_text_crdt(
  runtime: Runtime,
  address: String,
) -> Result(Nil, String) {
  let state = cell_get(runtime.cell)
  case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      case
        runtime_core.require_channel_type(
          core,
          address,
          channel.TextCrdtChannel,
        )
      {
        Ok(Nil) -> Ok(Nil)
        Error(error) -> Error(string.inspect(error))
      }
    Connecting | Failed(_) ->
      Error("resolve_text_crdt requires a ready document connection")
  }
}

@target(javascript)
/// Register a callback that the runtime calls for every local event and remote
/// event on the channel at `address`.
pub fn subscribe(
  runtime: Runtime,
  address: String,
  handler: fn(ChannelEvent) -> Nil,
) -> SubscriptionToken {
  subscribe_on(runtime, address, tree_types.DocumentCheckout, handler)
}

@target(javascript)
pub fn subscribe_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  handler: fn(ChannelEvent) -> Nil,
) -> SubscriptionToken {
  let state = cell_get(runtime.cell)
  let token_id = id.uuid_v4()
  cell_set(
    runtime.cell,
    State(..state, subscribers: [
      Subscriber(
        id: token_id,
        address: address,
        selector: selector,
        handler: handler,
      ),
      ..state.subscribers
    ]),
  )
  SubscriptionToken(runtime: runtime, id: token_id)
}

@target(javascript)
/// Remove a subscription. A second call has no more effect.
pub fn unsubscribe(token: SubscriptionToken) -> Nil {
  let runtime = token.runtime
  let state = cell_get(runtime.cell)
  cell_set(
    runtime.cell,
    State(
      ..state,
      subscribers: list.filter(state.subscribers, fn(subscriber) {
        subscriber.id != token.id
      }),
      tree_commit_subscribers: list.filter(
        state.tree_commit_subscribers,
        fn(subscriber) { subscriber.id != token.id },
      ),
      ripple_subscribers: list.filter(state.ripple_subscribers, fn(subscriber) {
        subscriber.0 != token.id
      }),
      presence_subscribers: list.filter(
        state.presence_subscribers,
        fn(subscriber) { subscriber.0 != token.id },
      ),
      ephemeral_subscription_ids: dict.delete(
        state.ephemeral_subscription_ids,
        token.id,
      ),
    ),
  )
}

@target(javascript)
/// Register a callback for commit metadata on one tree channel.
pub fn subscribe_tree_commits(
  runtime: Runtime,
  address: String,
  handler: fn(TreeCommitEvent) -> Nil,
) -> SubscriptionToken {
  subscribe_tree_commits_on(
    runtime,
    address,
    tree_types.DocumentCheckout,
    handler,
  )
}

@target(javascript)
pub fn subscribe_tree_commits_on(
  runtime: Runtime,
  address: String,
  selector: tree_types.CheckoutSelector,
  handler: fn(TreeCommitEvent) -> Nil,
) -> SubscriptionToken {
  let state = cell_get(runtime.cell)
  let token_id = id.uuid_v4()
  cell_set(
    runtime.cell,
    State(..state, tree_commit_subscribers: [
      TreeCommitSubscriber(
        id: token_id,
        address: address,
        selector: selector,
        handler: CommitHandler(handler),
        typed_view: None,
      ),
      ..state.tree_commit_subscribers
    ]),
  )
  SubscriptionToken(runtime: runtime, id: token_id)
}

@target(javascript)
/// Return the stable revision after acquisition, disposal, or runtime close.
pub fn tree_revertible_revision(
  revertible: TreeRevertible,
) -> fluid_ids.StableId {
  revertible.revision
}

@target(javascript)
@internal
pub fn tree_revertible_id(
  revertible: TreeRevertible,
) -> tree_types.RevertibleId {
  revertible.id
}

@target(javascript)
pub fn tree_revertible_status(
  revertible: TreeRevertible,
) -> TreeRevertibleStatus {
  let state = cell_get(revertible.runtime.cell)
  case core_from_phase(state.phase) {
    Some(core) ->
      case
        runtime_core.tree_revertible_is_valid_on(
          core,
          revertible.address,
          revertible.selector,
          revertible.id,
        )
      {
        True -> RevertibleValid
        False -> RevertibleDisposed
      }
    None -> RevertibleDisposed
  }
}

@target(javascript)
pub fn tree_dispose_revertible(
  revertible: TreeRevertible,
) -> Result(Nil, String) {
  let runtime = revertible.runtime
  let state = cell_get(runtime.cell)
  use core <- result.try(
    core_from_phase(state.phase)
    |> option.to_result("tree revertible is disposed"),
  )
  use core <- result.try(
    runtime_core.dispose_tree_revertible_on(
      core,
      revertible.address,
      revertible.selector,
      revertible.id,
    )
    |> result.map_error(string.inspect),
  )
  let #(state, disposals) =
    take_tree_revertible_disposals(
      State(..state, phase: phase_with_core(state.phase, core)),
      revertible.address,
      revertible.selector,
      revertible.id,
    )
  cell_set(runtime.cell, state)
  notify_tree_revertible_disposals(disposals)
  Ok(Nil)
}

@target(javascript)
pub fn tree_get_revertible(
  event: TreeCommitEvent,
  on_disposed: fn(TreeRevertible) -> Nil,
) -> Result(TreeRevertible, tree_error.Error) {
  use factory <- result.try(
    event.get_revertible
    |> option.to_result(tree_error.RuntimeFailure(
      "tree commit does not provide a revertible",
    )),
  )
  use revertible <- result.try(factory())
  let runtime = revertible.runtime
  let state = cell_get(runtime.cell)
  use _ <- result.try(
    core_from_phase(state.phase)
    |> option.to_result(tree_error.ClosedRuntime),
  )
  cell_set(
    runtime.cell,
    State(..state, tree_revertible_disposals: [
      TreeRevertibleDisposal(revertible, on_disposed),
      ..state.tree_revertible_disposals
    ]),
  )
  Ok(revertible)
}

@target(javascript)
pub fn tree_revert(
  revertible: TreeRevertible,
  dispose: Bool,
) -> Result(Nil, String) {
  let runtime = revertible.runtime
  let cell = runtime.cell
  let state = cell_get(cell)
  use _ <- result.try(require_no_tree_delivery(state, revertible.address))
  case state.phase, state.bootstrap {
    Ready(core, None), None -> {
      use #(core, events, outbound) <- result.try(
        runtime_core.revert_tree_on(
          core,
          revertible.address,
          revertible.selector,
          revertible.id,
        )
        |> result.map_error(string.inspect),
      )
      use core <- result.try(case dispose {
        False -> Ok(core)
        True ->
          runtime_core.dispose_tree_revertible_on(
            core,
            revertible.address,
            revertible.selector,
            revertible.id,
          )
          |> result.map_error(string.inspect)
      })
      let state = State(..state, phase: Ready(core, None))
      let #(state, disposals) = case dispose {
        False -> #(state, [])
        True ->
          take_tree_revertible_disposals(
            state,
            revertible.address,
            revertible.selector,
            revertible.id,
          )
      }
      cell_set(cell, state)
      prime_scoped_tree_commit_deliveries(cell, events)
      queue_outbound(cell, outbound)
      notify_tree_revertible_disposals(disposals)
      case cell_get(cell).phase {
        Ready(_, _) | Reconnecting(_) -> {
          fan_out_scoped(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
        Failed(reason) -> Error(reason)
        SuspendedPendingTree(_, reason) -> Error(reason)
        Connecting -> Error("tree revert requires a ready document connection")
      }
    }
    SuspendedPendingTree(_, reason), _ -> Error(reason)
    Ready(_, _), _ | Connecting, _ | Reconnecting(_), _ | Failed(_), _ ->
      Error("tree revert requires a ready document connection")
  }
}

@target(javascript)
/// The client id that the server assigned to this connection. The result is
/// `None` before the first handshake completes.
///
/// A reconnect does not keep the value. There is always *a* current id, and
/// `adopt_reconnect` replaces it with the id that the new handshake assigns.
/// That id can differ from the previous one. A caller that holds the id across
/// a disconnect must read it again. It must not use a cached value.
pub fn client_id(runtime: Runtime) -> Option(String) {
  client_id_of(cell_get(runtime.cell))
}

@target(javascript)
fn client_id_of(state: State) -> Option(String) {
  case state.phase {
    Ready(core, _) -> Some(core.client_id)
    Reconnecting(core) | SuspendedPendingTree(core, _) -> Some(core.client_id)
    Connecting | Failed(_) -> None
  }
}

@target(javascript)
/// Broadcast an ephemeral ripple to this document, with a `type` field and any
/// JSON `content`. A ripple does not sequence and no server stores it. It
/// expects no reply, and it has no ack, no resubmit, and no catch-up. The
/// function does nothing until the server assigns a client id, which is until
/// the first handshake completes.
pub fn send_ripple(
  runtime: Runtime,
  ripple_type: String,
  content: Json,
) -> Nil {
  let state = cell_get(runtime.cell)
  case state.channel, client_id_of(state) {
    Some(channel), Some(client_id) ->
      push_json(
        channel,
        "submitSignal",
        socket.encode_submit_ripple(
          client_id: client_id,
          ripple_type: ripple_type,
          content: content,
        ),
      )
    _, _ -> Nil
  }
}

@target(javascript)
/// Register a callback that the runtime calls for every inbound ephemeral
/// ripple on the document. The content stays a `Dynamic` value, for the caller
/// to decode. Remove the callback with `unsubscribe`.
pub fn subscribe_ripples(
  runtime: Runtime,
  handler: fn(SignalMessage(Dynamic)) -> Nil,
) -> SubscriptionToken {
  let state = cell_get(runtime.cell)
  let token_id = id.uuid_v4()
  cell_set(
    runtime.cell,
    State(
      ..state,
      ripple_subscribers: [#(token_id, handler), ..state.ripple_subscribers],
      ephemeral_subscription_ids: dict.insert(
        state.ephemeral_subscription_ids,
        token_id,
        Nil,
      ),
    ),
  )
  SubscriptionToken(runtime, token_id)
}

@target(javascript)
/// Push a command on the presence lane, which is `joinPresence`,
/// `updatePresence`, or `leavePresence`. The function does nothing before the
/// channel exists.
///
/// Unlike `send_ripple`, this function does not wait for a client id. A
/// presence payload carries no identity at all, because the server derives the
/// key and the session from the authenticated connection.
pub fn send_presence(runtime: Runtime, event: String, payload: Json) -> Nil {
  case cell_get(runtime.cell).channel {
    Some(channel) -> push_json(channel, event, payload)
    None -> Nil
  }
}

@target(javascript)
/// Register a callback for every frame on the presence lane, both a data frame
/// and a lifecycle frame. Each data-frame payload stays the raw event JSON, as
/// a `String`, for the typed driver to decode with its own decoder.
///
/// If the current connection is ready, call the handler with its session
/// before returning. No data frames or past sessions are replayed.
/// Remove the callback with `unsubscribe`.
pub fn subscribe_presence(
  runtime: Runtime,
  handler: fn(PresenceFrame) -> Nil,
) -> SubscriptionToken {
  let state = cell_get(runtime.cell)
  let token_id = id.uuid_v4()
  cell_set(
    runtime.cell,
    State(
      ..state,
      presence_subscribers: [#(token_id, handler), ..state.presence_subscribers],
      ephemeral_subscription_ids: dict.insert(
        state.ephemeral_subscription_ids,
        token_id,
        Nil,
      ),
    ),
  )
  case state.phase {
    Ready(core, _) ->
      observe("presence subscriber", fn() {
        handler(PresenceSession(core.client_id, supports_presence(runtime)))
      })
    _ -> Nil
  }
  SubscriptionToken(runtime, token_id)
}

@target(javascript)
/// Whether the handshake of the *current* connection announced `presence_v1`.
/// The result is `False` before the first handshake settles.
pub fn supports_presence(runtime: Runtime) -> Bool {
  socket.supports_feature(
    cell_get(runtime.cell).supported_features,
    socket.feature_presence_v1,
  )
}

@target(javascript)
/// The authenticated user id that this runtime connected with. Server presence
/// derives its presence key from the same value. Ripple mode reads that value
/// here, so the two implementations use the same key for their rosters.
pub fn user_id(runtime: Runtime) -> String {
  cell_get(runtime.cell).connect_message.client.user.id
}

@target(javascript)
/// A hook that injects a fault. It closes the socket, so that the runtime runs
/// its reconnect and reconcile path.
pub fn force_reconnect(runtime: Runtime) -> Nil {
  let state = cell_get(runtime.cell)
  case state.phase, state.channel {
    Ready(core, _), Some(channel) -> {
      let phase = Reconnecting(core)
      cell_set(
        runtime.cell,
        State(..discard_pending_outbound(state), phase: phase),
      )
      notify_session_lost(runtime.cell, state.phase)
      channel.drop()
    }
    Ready(_, _), None
    | Connecting, _
    | Reconnecting(_), _
    | SuspendedPendingTree(_, _), _
    | Failed(_), _
    -> Nil
  }
}

@target(javascript)
/// Go offline and stay offline. The function holds the connection closed, and
/// the document continues to accept local edits. `go_online` opens the
/// connection again.
///
/// The phase stays at `Reconnecting`, which is a state that the runtime already
/// serves in full. A read and an edit both work, the edits collect as pending
/// entries, and the rejoin handshake carries `last_seen` and sends them. This
/// function adds no state machine. The one new behaviour is that the socket
/// does not open again by itself.
///
/// An offline toggle needs this function, and neither of the two similar hooks
/// gives it. `force_reconnect` goes away and comes back with no interval
/// between. `close` is terminal, and to reconnect after it means a new runtime,
/// whose empty core holds none of the edits from that interval.
pub fn go_offline(runtime: Runtime) -> Nil {
  let state = cell_get(runtime.cell)
  case state.phase, state.channel {
    Ready(core, _), Some(channel) -> {
      let phase = Reconnecting(core)
      cell_set(
        runtime.cell,
        State(..discard_pending_outbound(state), phase: phase),
      )
      notify_session_lost(runtime.cell, state.phase)
      channel.hold()
    }
    Ready(_, _), None
    | Connecting, _
    | Reconnecting(_), _
    | SuspendedPendingTree(_, _), _
    | Failed(_), _
    -> Nil
  }
}

@target(javascript)
/// Return from `go_offline`. The function does nothing unless the connection is
/// held, so an interface can bind it to a toggle and does not have to track the
/// phase.
pub fn go_online(runtime: Runtime) -> Nil {
  let state = cell_get(runtime.cell)
  case state.phase, state.channel {
    Reconnecting(_), Some(channel) -> channel.resume()
    Reconnecting(_), None
    | Connecting, _
    | Ready(_, _), _
    | SuspendedPendingTree(_, _), _
    | Failed(_), _
    -> Nil
  }
}

@target(javascript)
pub fn close(runtime: Runtime) -> Nil {
  let state = cell_get(runtime.cell)
  use <- bool.guard(state.closed, Nil)
  cell_set(
    runtime.cell,
    State(
      ..state,
      closed: True,
      phase: Failed("runtime closed"),
      channel: None,
      subscribers: [],
      claim_waiters: dict.new(),
      alias_waiters: dict.new(),
      acquire_waiters: dict.new(),
      tree_commit_subscribers: [],
      tree_commit_settlements: dict.new(),
      tree_commit_deliveries: dict.new(),
      tree_revertible_disposals: [],
      pending_summary: None,
      next_summary_attempt_id: 0,
      bootstrap: None,
      bootstrap_generation: state.bootstrap_generation + 1,
    ),
  )
  notify_tree_revertible_disposals(state.tree_revertible_disposals)
  abort_outcome_waiters(state)
  abort_pending_summary(state)
  notify_session_lost(runtime.cell, state.phase)
  case state.channel {
    Some(channel) -> channel.close()
    None -> Nil
  }
}

@target(javascript)
fn take_tree_revertible_disposals(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  id: tree_types.RevertibleId,
) -> #(State, List(TreeRevertibleDisposal)) {
  let #(retained, removed) =
    list.partition(state.tree_revertible_disposals, fn(disposal) {
      let revertible = disposal.revertible
      revertible.address != address
      || revertible.selector != selector
      || revertible.id != id
    })
  #(State(..state, tree_revertible_disposals: retained), removed)
}

@target(javascript)
fn notify_tree_revertible_disposals(
  disposals: List(TreeRevertibleDisposal),
) -> Nil {
  list.each(disposals, fn(disposal) {
    observe("tree revertible disposal", fn() {
      disposal.handler(disposal.revertible)
    })
  })
}

@target(javascript)
/// Whether the document is caught up, which is true when the server acked every
/// local edit. The confirmed state is then complete and stable.
pub fn is_synced(runtime: Runtime) -> Bool {
  flush_outbound(runtime.cell)
  let state = cell_get(runtime.cell)
  use <- bool.guard(state.bootstrap != None, False)
  case state.phase {
    Ready(core, None) -> runtime_core.is_synced(core)
    Ready(_, Some(_))
    | Connecting
    | Reconnecting(_)
    | SuspendedPendingTree(_, _)
    | Failed(_) -> False
  }
}

@target(javascript)
pub fn connection_observation(
  runtime: Runtime,
) -> runtime_core.ConnectionObservation {
  let state = cell_get(runtime.cell)
  case state.phase {
    Connecting -> runtime_core.connection_observation(None, "connecting", None)
    Reconnecting(core) ->
      runtime_core.connection_observation(Some(core), "reconnecting", None)
    Ready(core, Some(_)) ->
      runtime_core.connection_observation(Some(core), "catching-up", None)
    Ready(core, None) ->
      case state.bootstrap {
        Some(_) ->
          runtime_core.connection_observation(Some(core), "catching-up", None)
        None -> runtime_core.connection_observation(Some(core), "ready", None)
      }
    SuspendedPendingTree(core, reason) ->
      runtime_core.connection_observation(Some(core), "suspended", Some(reason))
    Failed(reason) ->
      runtime_core.connection_observation(None, "failed", Some(reason))
  }
}

@target(javascript)
/// Take a snapshot of the connection state and the sequencing state, for
/// diagnostics. The function does not change the runtime, and a debug interface
/// can call it repeatedly.
pub fn diagnostics(runtime: Runtime) -> Diagnostics {
  let state = cell_get(runtime.cell)
  case state.phase {
    Connecting ->
      Diagnostics(
        phase: "connecting",
        client_id: None,
        last_seen_sequence_number: None,
        next_client_sequence_number: None,
        in_flight_count: 0,
        buffered_out_of_order_count: 0,
        resubmit_checkpoint: None,
        synced: False,
        operations_since_summary: 0,
        summary_pending: False,
      )
    Reconnecting(core) ->
      diagnostics_from_core(core, "reconnecting", None, False, state)
    SuspendedPendingTree(core, reason) ->
      diagnostics_from_core(
        core,
        "suspended-pending-tree: " <> reason,
        None,
        False,
        state,
      )
    Ready(core, Some(checkpoint)) ->
      diagnostics_from_core(core, "catching-up", Some(checkpoint), False, state)
    Ready(core, None) ->
      case state.bootstrap {
        Some(_) ->
          diagnostics_from_core(core, "catching-up", None, False, state)
        None ->
          diagnostics_from_core(
            core,
            "ready",
            None,
            runtime_core.is_synced(core),
            state,
          )
      }
    Failed(reason) ->
      Diagnostics(
        phase: "failed: " <> reason,
        client_id: None,
        last_seen_sequence_number: None,
        next_client_sequence_number: None,
        in_flight_count: 0,
        buffered_out_of_order_count: 0,
        resubmit_checkpoint: None,
        synced: False,
        operations_since_summary: 0,
        summary_pending: False,
      )
  }
}

@target(javascript)
fn diagnostics_from_core(
  core: runtime_core.Core,
  phase: String,
  checkpoint: Option(Int),
  synced: Bool,
  state: State,
) -> Diagnostics {
  Diagnostics(
    phase: phase,
    client_id: Some(core.client_id),
    last_seen_sequence_number: Some(core.last_seen_sequence_number),
    next_client_sequence_number: Some(core.next_client_sequence_number),
    in_flight_count: list.length(core.in_flight),
    buffered_out_of_order_count: list.length(core.out_of_order),
    resubmit_checkpoint: checkpoint,
    synced: synced,
    operations_since_summary: runtime_core.operations_since_summary(core),
    summary_pending: state.summary_armed || state.pending_summary != None,
  )
}

@target(javascript)
/// Replace the scheduler of the runtime. This is a test seam for the in-memory
/// hub, which binds the delayed work to its logical clock. A production runtime
/// keeps the real `setTimeout` function that it started with. You can call this
/// function before the first delayed operation is scheduled.
pub fn set_scheduler(
  runtime: Runtime,
  scheduler: transport_js.Scheduler,
) -> Nil {
  cell_set(runtime.cell, State(..cell_get(runtime.cell), scheduler: scheduler))
}

@target(javascript)
/// Schedule delayed work with the runtime clock.
pub fn schedule(
  runtime: Runtime,
  action: fn() -> Nil,
  milliseconds: Int,
) -> Nil {
  let _cancel = cell_get(runtime.cell).scheduler.schedule(action, milliseconds)
  Nil
}

@target(javascript)
/// Install the automatic summarization policy. A value of `None` clears it.
pub fn auto_summarize(
  runtime: Runtime,
  policy: Option(summary_policy.Policy),
) -> Nil {
  // Arming waits for the next sequenced operation rather than happening here:
  // the operation path is the one place that knows the phase has settled, and a
  // document already past the threshold is the common case on a busy room.
  let state = cell_get(runtime.cell)
  let policy = case state.seed {
    Some(seed) ->
      case runtime_core.seed_has_tree(seed) {
        True -> None
        False -> policy
      }
    None -> policy
  }
  cell_set(runtime.cell, State(..state, auto_summary: policy))
}

@target(javascript)
/// How far the document moved past the newest checkpoint that this client knows
/// about. The result is zero before the first handshake.
pub fn operations_since_summary(runtime: Runtime) -> Int {
  case cell_get(runtime.cell).phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      runtime_core.operations_since_summary(core)
    Connecting | Failed(_) -> 0
  }
}

@target(javascript)
/// Schedule an attempt to summarize, if the policy asks for one and no attempt
/// is pending.
///
/// The delay keeps the cost of a room low. Every client crosses the threshold
/// on the same operation. Each client then waits for a different interval,
/// which comes from its id. The first published summary advances
/// `last_summary_sequence_number` on every client. The rest of the room checks
/// again on its wake-up and stops. A lost race costs one unnecessary
/// upload, and nothing more.
fn arm_summary(cell: Cell(State), core: runtime_core.Core) -> Nil {
  let state = cell_get(cell)
  use <- bool.guard(runtime_core.has_tree(core), Nil)
  case state.auto_summary, state.summary_armed, state.pending_summary {
    Some(policy), False, None ->
      case runtime_core.wants_summary(core, policy) {
        False -> Nil
        True -> {
          cell_set(cell, State(..state, summary_armed: True))
          let _ =
            state.scheduler.schedule(
              fn() { attempt_summary(cell) },
              runtime_core.summary_jitter_milliseconds(core, policy),
            )
          Nil
        }
      }
    _, _, _ -> Nil
  }
}

@target(javascript)
/// The wake-up of the policy. The function makes the decision again against the
/// core as it is now, because a summary from a peer that arrives in the delay
/// window is the condition that this wake-up looks for.
fn attempt_summary(cell: Cell(State)) -> Nil {
  let state = cell_get(cell)
  cell_set(cell, State(..state, summary_armed: False))
  case state.phase, state.auto_summary, state.pending_summary {
    Ready(core, None), Some(policy), None ->
      case runtime_core.wants_summary(core, policy) {
        False -> Nil
        True -> {
          // Publication failure leaves the checkpoint unchanged. The next
          // sequenced operation can arm another attempt.
          let _ = summarize(Runtime(cell: cell))
          Nil
        }
      }
    Ready(_, None), None, _
    | Ready(_, None), Some(_), Some(_)
    | Ready(_, Some(_)), _, _
    | Connecting, _, _
    | Reconnecting(_), _, _
    | SuspendedPendingTree(_, _), _, _
    | Failed(_), _, _
    -> Nil
  }
}

@target(javascript)
/// Summarize the current confirmed state of the document to the storage of
/// Floodgate. A later client can then start from that snapshot, and it does not
/// replay the full operation history. The promise resolves after `summaryAck`
/// with the published Git commit ID. The connection must be synchronized, and
/// the token must carry the `summary:write` scope.
///
/// The upload is asynchronous. The sequence number
/// of that operation comes from the live core at push time, and not at the
/// start of the upload, so a concurrent local edit cannot collide with it.
///
/// The attempt expires after nine seconds. Expiry releases the pending slot
/// without changing the checkpoint or discarding edits. A later valid
/// sequenced acknowledgement still updates the global checkpoint.
pub fn summarize(runtime: Runtime) -> Promise(Result(String, String)) {
  let cell = runtime.cell
  let state = cell_get(cell)
  case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      case runtime_core.has_tree(core) && core.persistence == None {
        True ->
          promise.resolve(Error("tree summary publication is not supported"))
        False -> summarize_native(cell, state)
      }
    Connecting | Failed(_) -> summarize_native(cell, state)
  }
}

@target(javascript)
fn summarize_native(
  cell: Cell(State),
  state: State,
) -> Promise(Result(String, String)) {
  case state.pending_summary {
    Some(_) ->
      promise.resolve(Error("a summary publication is already pending"))
    None ->
      case state.phase, state.channel {
        Ready(core, None), Some(_) ->
          case state.connect_message.token {
            None -> promise.resolve(Error("summarize requires an auth token"))
            Some(token) ->
              case runtime_core.is_synced(core) {
                False ->
                  promise.resolve(Error(
                    "summarize requires the client to be caught up; retry once "
                    <> "in-flight edits have been acknowledged",
                  ))
                True ->
                  case runtime_core.generate_summary(core) {
                    Error(error) ->
                      promise.resolve(Error(string.inspect(error)))
                    Ok(#(core, captured)) -> {
                      let hierarchy = fluid_document.encode(captured)
                      case hierarchy {
                        Error(error) ->
                          promise.resolve(Error(string.inspect(error)))
                        Ok(hierarchy) -> {
                          let #(published, resolve) = promise.start()
                          let attempt_id = state.next_summary_attempt_id
                          cell_set(
                            cell,
                            State(
                              ..state,
                              phase: Ready(core, None),
                              pending_summary: Some(
                                PendingSummary(
                                  "",
                                  core.client_id,
                                  -1,
                                  None,
                                  fluid_document.sequence_number(captured),
                                  attempt_id,
                                  resolve,
                                  fn() { Nil },
                                ),
                              ),
                              next_summary_attempt_id: attempt_id + 1,
                            ),
                          )
                          let cancel =
                            state.scheduler.schedule(
                              fn() {
                                resolve_summary_attempt(
                                  cell,
                                  attempt_id,
                                  Error("summary publication timed out"),
                                )
                              },
                              9000,
                            )
                          let current = cell_get(cell)
                          case current.pending_summary {
                            Some(pending) if pending.attempt_id == attempt_id ->
                              cell_set(
                                cell,
                                State(
                                  ..current,
                                  pending_summary: Some(
                                    PendingSummary(
                                      ..pending,
                                      cancel_deadline: cancel,
                                    ),
                                  ),
                                ),
                              )
                            _ -> cancel()
                          }
                          let _ =
                            git_storage.stage_hierarchy(
                              base_url: state.http_base_url,
                              tenant: state.connect_message.tenant_id,
                              token: token,
                              tree: hierarchy,
                            )
                            |> promise.map(fn(result) {
                              case result {
                                Error(error) ->
                                  resolve_summary_attempt(
                                    cell,
                                    attempt_id,
                                    Error(git_storage.error_to_string(error)),
                                  )
                                Ok(tree_sha) ->
                                  finish_summarize(cell, tree_sha, attempt_id)
                              }
                            })
                          published
                        }
                      }
                    }
                  }
              }
          }
        Ready(_, None), None
        | Ready(_, Some(_)), _
        | Connecting, _
        | Reconnecting(_), _
        | SuspendedPendingTree(_, _), _
        | Failed(_), _
        ->
          promise.resolve(Error(
            "summarize is only available once the connection is fully synced",
          ))
      }
  }
}

@target(javascript)
/// List the stored summary versions of the document, newest first. This is the
/// client half of the `getVersions` function of Fluid. The token must carry the
/// `doc:read` scope.
pub fn get_versions(
  runtime: Runtime,
  count: Int,
) -> Promise(Result(List(git_storage.SummaryVersion), String)) {
  let state = cell_get(runtime.cell)
  case state.connect_message.token {
    None -> promise.resolve(Error("listing versions requires an auth token"))
    Some(token) ->
      git_storage.fetch_versions(
        base_url: state.http_base_url,
        tenant: state.connect_message.tenant_id,
        token: token,
        document: state.connect_message.document_id,
        count: count,
      )
      |> promise.map(result.map_error(_, git_storage.error_to_string))
  }
}

@target(javascript)
/// Inspect the snapshot that a published summary commit captured.
/// `get_versions` and the resolution of `summarize` both give the commit ID.
/// The function does not change the live document. It reads the stored
/// channels at one point in time. It omits the document restore context.
pub fn load_version(
  runtime: Runtime,
  handle: String,
) -> Promise(Result(summary_blob.SummaryBlob, String)) {
  let state = cell_get(runtime.cell)
  case state.connect_message.token {
    None -> promise.resolve(Error("loading a version requires an auth token"))
    Some(token) ->
      git_storage.fetch_hierarchy(
        base_url: state.http_base_url,
        tenant: state.connect_message.tenant_id,
        token: token,
        commit_id: handle,
      )
      |> promise.map(fn(result) {
        use tree <- result.try(
          result |> result.map_error(git_storage.error_to_string),
        )
        decode_document(tree) |> result.map(fluid_document.inspect)
      })
  }
}

@target(javascript)
/// Stamp the summarize operation that references the uploaded snapshot tree,
/// and push it. The function reads the live state again, so it builds the
/// operation from the current core. The client sequence number of that
/// operation thus stays above the number of every edit that arrived during the
/// asynchronous upload.
/// Flush deferred attachments before reserving the proposal sequence number.
fn finish_summarize(
  cell: Cell(State),
  tree_sha: String,
  attempt_id: Int,
) -> Nil {
  let state = cell_get(cell)
  case state.phase, state.channel, state.pending_summary {
    Ready(core, None), Some(_), Some(pending)
      if pending.attempt_id == attempt_id && core.client_id == pending.client_id
    -> flush_outbound(cell)
    _, _, _ -> Nil
  }
  let state = cell_get(cell)
  case state.phase, state.channel, state.pending_summary {
    Ready(core, None), Some(channel), Some(pending)
      if pending.attempt_id == attempt_id && core.client_id == pending.client_id
    -> {
      let #(core, outbound) =
        runtime_core.build_summarize(
          core,
          handle: tree_sha,
          message: "watershed summary",
          reference_sequence_number: pending.snapshot_sequence_number,
        )
      cell_set(
        cell,
        State(
          ..state,
          phase: Ready(core, None),
          pending_summary: Some(
            PendingSummary(
              ..pending,
              tree_id: tree_sha,
              client_sequence_number: outbound.client_sequence_number,
            ),
          ),
        ),
      )
      push_json(
        channel,
        "submitOp",
        socket.encode_submit_operation(pending.client_id, [[outbound]]),
      )
    }
    Ready(_, None), Some(_), Some(pending) if pending.attempt_id == attempt_id ->
      resolve_summary_attempt(
        cell,
        attempt_id,
        Error("summary publication was interrupted"),
      )
    Ready(_, None), Some(_), None -> Nil
    Ready(_, None), Some(_), Some(_) -> Nil
    Ready(_, None), None, _
    | Ready(_, Some(_)), _, _
    | Connecting, _, _
    | Reconnecting(_), _, _
    | SuspendedPendingTree(_, _), _, _
    | Failed(_), _, _
    ->
      resolve_summary_attempt(
        cell,
        attempt_id,
        Error("summary publication was interrupted"),
      )
  }
}

@target(javascript)
fn resolve_pending_summary(
  cell: Cell(State),
  outcome: Result(String, String),
) -> Nil {
  let state = cell_get(cell)
  case state.pending_summary {
    None -> Nil
    Some(pending) -> {
      cell_set(cell, State(..state, pending_summary: None))
      pending.cancel_deadline()
      observe("summary publication", fn() { pending.resolve(outcome) })
    }
  }
}

@target(javascript)
fn resolve_summary_attempt(
  cell: Cell(State),
  attempt_id: Int,
  outcome: Result(String, String),
) -> Nil {
  case cell_get(cell).pending_summary {
    Some(pending) if pending.attempt_id == attempt_id ->
      resolve_pending_summary(cell, outcome)
    _ -> Nil
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Transport callbacks
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// A join succeeded, so send `connect_document`. On the first join that message
/// starts the handshake. On a rejoin that Phoenix performed by itself, it
/// starts the handshake again, with the last sequence number that this client
/// saw, so the server pushes the delta only.
fn on_join(cell: Cell(State)) -> Nil {
  invalidate_bootstrap(cell)
  let state = cell_get(cell)
  case state.channel {
    None -> Nil
    Some(channel) ->
      case state.phase {
        Connecting -> push_connect(channel, state.connect_message, None)
        Reconnecting(core) ->
          push_connect(
            channel,
            state.connect_message,
            Some(core.last_seen_sequence_number),
          )
        Ready(core, _) -> {
          // Rejoin without an intervening close event; treat as reconnect.
          let phase = Reconnecting(core)
          cell_set(cell, State(..discard_pending_outbound(state), phase: phase))
          notify_session_lost(cell, state.phase)
          let current = cell_get(cell)
          use <- bool.guard(
            current.bootstrap_generation != state.bootstrap_generation,
            Nil,
          )
          push_connect(
            channel,
            state.connect_message,
            Some(core.last_seen_sequence_number),
          )
        }
        Failed(_) | SuspendedPendingTree(_, _) -> Nil
      }
  }
}

@target(javascript)
fn on_close(cell: Cell(State)) -> Nil {
  invalidate_bootstrap(cell)
  let state = cell_get(cell)
  case state.phase {
    // Preserve the core so kernel/pending/in-flight survive the reconnect.
    Ready(core, _) | Reconnecting(core) -> {
      let phase = Reconnecting(core)
      cell_set(
        cell,
        State(
          ..discard_pending_outbound(state),
          phase: phase,
          pending_summary: None,
        ),
      )
      abort_pending_summary(state)
      notify_session_lost(cell, state.phase)
      // A restored core starts here before its initial readiness callback.
      fire_ready(cell, Error("transport closed before initial readiness"))
    }
    Connecting -> fail(cell, "transport closed before initial readiness")
    Failed(_) | SuspendedPendingTree(_, _) -> Nil
  }
}

@target(javascript)
fn on_event(cell: Cell(State), event: String, payload: String) -> Nil {
  case event {
    "connect_document_success" -> on_connect_success(cell, payload)
    "connect_document_error" -> on_connect_error(cell, payload)
    "op" -> on_operation(cell, payload)
    "nack" -> on_nack(cell, payload)
    "signal" -> on_ripple(cell, payload)
    "presence_state" -> notify_presence(cell, PresenceState(payload))
    "presence_diff" -> notify_presence(cell, PresenceDiff(payload))
    "presence_error" -> notify_presence(cell, PresenceError(payload))
    _ -> Nil
  }
}

@target(javascript)
fn on_connect_success(cell: Cell(State), payload: String) -> Nil {
  case json.parse(payload, socket.connection_envelope_decoder()) {
    Error(_) -> fail(cell, "malformed connect_document_success payload")
    Ok(connection) -> {
      let connected = connection.handshake
      // Record what this connection negotiated before anything acts on it, and
      // on both paths — a reconnect may land on a different node with a
      // different answer.
      cell_set(
        cell,
        State(
          ..cell_get(cell),
          supported_features: connected.supported_features,
          writable: connected.mode == WriteMode,
        ),
      )
      let state = cell_get(cell)
      case state.phase {
        Connecting -> begin_bootstrap(cell, connection)
        Reconnecting(core) -> {
          case runtime_core.adopt_reconnect(core, connected) {
            Error(error) ->
              fail(cell, "reconnect failed: " <> string.inspect(error))
            Ok(core) -> {
              let checkpoint = case connected.checkpoint_sequence_number {
                Some(checkpoint) -> checkpoint
                None ->
                  connection.initial_messages
                  |> list.last
                  |> result.map(fn(envelope) {
                    envelope.message.sequence_number
                  })
                  |> result.unwrap(core.last_seen_sequence_number)
              }
              settle_reconnect(cell, core, checkpoint)
              apply_received_operations(cell, connection.initial_messages)
              case cell_get(cell).phase {
                Ready(current, _) -> {
                  case runtime_core.reconnect_barrier_active(current) {
                    True -> {
                      let _ =
                        state.scheduler.schedule(
                          fn() { reconnect_deadline(cell, current.client_id) },
                          10_000,
                        )
                      Nil
                    }
                    False -> Nil
                  }
                  maybe_request_operations(
                    state.channel,
                    runtime_core.catch_up_from(current, checkpoint),
                  )
                  // Presence is unsequenced, so it does not wait for the
                  // operation catch-up.
                  case session_current(cell, state.bootstrap_generation) {
                    True -> notify_presence_session(cell, current)
                    False -> Nil
                  }
                }
                Connecting
                | Reconnecting(_)
                | SuspendedPendingTree(_, _)
                | Failed(_) -> Nil
              }
            }
          }
        }
        Ready(_, _) ->
          case state.bootstrap {
            Some(_) -> begin_bootstrap(cell, connection)
            None -> Nil
          }
        Failed(_) | SuspendedPendingTree(_, _) -> Nil
      }
    }
  }
}

@target(javascript)
/// Fetch the summary under the current bootstrap generation. Live operations
/// remain buffered until the summary and all prefix pages have loaded.
fn decode_document(
  tree: fluid_summary.SummaryEntry,
) -> Result(fluid_document.DocumentSummary, String) {
  use session <- result.try(
    fluid_ids.session_id(id.uuid_v4()) |> result.map_error(string.inspect),
  )
  use view <- result.try(
    fluid_ids.stable_id(id.uuid_v4()) |> result.map_error(string.inspect),
  )
  fluid_document.decode(tree, None, session, view)
  |> result.map_error(string.inspect)
}

@target(javascript)
fn load_summary_then_bootstrap(
  cell: Cell(State),
  state: State,
  connection: wire.ConnectionEnvelope,
  context: SummaryContext,
  generation: Int,
) -> Nil {
  case state.connect_message.token {
    None -> fail(cell, "loading a summarized document requires an auth token")
    Some(token) -> {
      let _ =
        git_storage.fetch_hierarchy(
          base_url: state.http_base_url,
          tenant: state.connect_message.tenant_id,
          token: token,
          commit_id: context.handle,
        )
        |> promise.map(fn(result) {
          use <- bool.guard(!bootstrap_current(cell, generation), Nil)
          case result {
            Error(error) ->
              fail(
                cell,
                "summary load failed: " <> git_storage.error_to_string(error),
              )
            Ok(tree) ->
              case decode_document(tree) {
                Error(error) -> fail(cell, "summary decode failed: " <> error)
                Ok(summary) ->
                  finish_bootstrap(cell, connection, Some(summary), generation)
              }
          }
        })
      Nil
    }
  }
}

@target(javascript)
/// Bootstrap the core, from a summary if one exists, and then run `on_ready`.
fn finish_bootstrap(
  cell: Cell(State),
  connection: wire.ConnectionEnvelope,
  summary: Option(fluid_document.DocumentSummary),
  generation: Int,
) -> Nil {
  use <- bool.guard(!bootstrap_current(cell, generation), Nil)
  let bootstrapped = case cell_get(cell).seed {
    Some(seed) ->
      case runtime_core.prepare_seed(seed, fn() { id.uuid_v4() }) {
        Ok(seed) -> runtime_core.bootstrap_seeded_enveloped(connection, seed)
        Error(error) -> Error(error)
      }
    None ->
      case summary {
        Some(summary) ->
          runtime_core.bootstrap_document_enveloped(connection, summary)
        None -> runtime_core.bootstrap_enveloped(connection, summary: None)
      }
  }
  case bootstrapped {
    Ok(bootstrapped) -> continue_bootstrap(cell, bootstrapped, generation)
    Error(error) -> fail(cell, "bootstrap failed: " <> string.inspect(error))
  }
}

@target(javascript)
/// Complete one bootstrap step. The function makes the document ready, or it
/// reads the missing prefix of the history from the deltas REST endpoint and
/// continues. That read is asynchronous, and it can need several rounds. A
/// bootstrap must not complete on a history with a gap, so every failure here
/// moves the cell to `Failed`.
fn continue_bootstrap(
  cell: Cell(State),
  bootstrapped: runtime_core.Bootstrapped,
  generation: Int,
) -> Nil {
  use <- bool.guard(!bootstrap_current(cell, generation), Nil)
  case bootstrapped {
    runtime_core.Complete(core) -> {
      cell_set(cell, State(..cell_get(cell), phase: Ready(core, None)))
      drain_bootstrap(cell, generation)
    }
    runtime_core.MissingPrefix(core, checkpoint, from, to) -> {
      let state = cell_get(cell)
      case state.connect_message.token {
        None -> fail(cell, "history catch-up requires an auth token")
        Some(token) -> {
          let _ =
            git_storage.fetch_enveloped_deltas(
              base_url: state.http_base_url,
              tenant: state.connect_message.tenant_id,
              token: token,
              document: state.connect_message.document_id,
              from: from,
              to: to,
            )
            |> promise.map(fn(result) {
              use <- bool.guard(!bootstrap_current(cell, generation), Nil)
              case result {
                Error(error) ->
                  fail(
                    cell,
                    "history catch-up failed: "
                      <> git_storage.error_to_string(error),
                  )
                Ok(deltas) ->
                  case
                    runtime_core.resume_bootstrap_envelopes(
                      core,
                      checkpoint: checkpoint,
                      deltas: deltas,
                    )
                  {
                    Ok(next) -> continue_bootstrap(cell, next, generation)
                    Error(error) ->
                      fail(cell, "bootstrap failed: " <> string.inspect(error))
                  }
              }
            })
          Nil
        }
      }
    }
  }
}

@target(javascript)
fn begin_bootstrap(
  cell: Cell(State),
  connection: wire.ConnectionEnvelope,
) -> Nil {
  let connected = connection.handshake
  let state = cell_get(cell)
  let generation = state.bootstrap_generation + 1
  let state =
    State(
      ..state,
      phase: Connecting,
      bootstrap_generation: generation,
      bootstrap: Some(Bootstrap([], 0, 0, False)),
    )
  cell_set(cell, state)
  case state.seed, connected.summary_context {
    Some(_), _ | None, None ->
      finish_bootstrap(cell, connection, None, generation)
    None, Some(context) ->
      load_summary_then_bootstrap(cell, state, connection, context, generation)
  }
}

@target(javascript)
fn invalidate_bootstrap(cell: Cell(State)) -> Nil {
  let state = cell_get(cell)
  let phase = case state.bootstrap, state.phase {
    Some(_), Ready(core, _) ->
      case runtime_core.has_pending_tree(core) {
        True -> Ready(core, None)
        False -> Connecting
      }
    _, phase -> phase
  }
  cell_set(
    cell,
    State(
      ..state,
      phase: phase,
      bootstrap: None,
      bootstrap_generation: state.bootstrap_generation + 1,
    ),
  )
}

@target(javascript)
fn bootstrap_current(cell: Cell(State), generation: Int) -> Bool {
  let state = cell_get(cell)
  state.bootstrap_generation == generation && state.bootstrap != None
}

@target(javascript)
@external(javascript, "./ws_ffi.mjs", "byteSize")
fn payload_byte_size(payload: String) -> Int

@target(javascript)
fn buffer_bootstrap(
  cell: Cell(State),
  state: State,
  bootstrap: Bootstrap,
  payload: String,
) -> Nil {
  let bytes = bootstrap.payload_bytes + payload_byte_size(payload)
  case bytes > 16 * 1024 * 1024 {
    True -> fail(cell, "bootstrap payload byte limit exceeded")
    False ->
      case json.parse(payload, socket.operation_envelopes_decoder()) {
        Error(_) -> fail(cell, "malformed op payload")
        Ok(message) -> {
          let count = bootstrap.operation_count + list.length(message.ops)
          case count > 10_000 {
            True -> fail(cell, "bootstrap operation limit exceeded")
            False -> {
              cell_set(
                cell,
                State(
                  ..state,
                  bootstrap: Some(
                    Bootstrap(
                      ..bootstrap,
                      batches: [message.ops, ..bootstrap.batches],
                      operation_count: count,
                      payload_bytes: bytes,
                    ),
                  ),
                ),
              )
              drain_bootstrap(cell, state.bootstrap_generation)
            }
          }
        }
      }
  }
}

@target(javascript)
fn drain_bootstrap(cell: Cell(State), generation: Int) -> Nil {
  use <- bool.guard(!bootstrap_current(cell, generation), Nil)
  let state = cell_get(cell)
  case state.bootstrap, state.phase {
    Some(bootstrap), Ready(_, _) if !bootstrap.draining -> {
      cell_set(
        cell,
        State(
          ..state,
          bootstrap: Some(Bootstrap(..bootstrap, batches: [], draining: True)),
        ),
      )
      bootstrap.batches
      |> list.reverse
      |> list.each(fn(operations) {
        use <- bool.guard(!bootstrap_current(cell, generation), Nil)
        apply_received_operations(cell, operations)
      })
      use <- bool.guard(!bootstrap_current(cell, generation), Nil)
      let state = cell_get(cell)
      let assert Some(bootstrap) = state.bootstrap
      cell_set(
        cell,
        State(..state, bootstrap: Some(Bootstrap(..bootstrap, draining: False))),
      )
      case bootstrap.batches, state.phase {
        [], Ready(core, _) ->
          case core.out_of_order {
            [] -> {
              cell_set(cell, State(..cell_get(cell), bootstrap: None))
              fire_ready(cell, Ok(Nil))
              let current = cell_get(cell)
              case current.phase {
                Ready(core, _) if current.bootstrap_generation == generation ->
                  notify_presence_session(cell, core)
                _ -> Nil
              }
            }
            [_, ..] -> Nil
          }
        [_, ..], _ -> drain_bootstrap(cell, generation)
        _, _ -> Nil
      }
    }
    _, _ -> Nil
  }
}

@target(javascript)
fn on_connect_error(cell: Cell(State), payload: String) -> Nil {
  case json.parse(payload, socket.connect_error_decoder()) {
    Ok(error) -> fail(cell, error.message)
    Error(_) -> fail(cell, "connect_document_error")
  }
}

@target(javascript)
fn on_operation(cell: Cell(State), payload: String) -> Nil {
  flush_outbound(cell)
  let state = cell_get(cell)
  case state.bootstrap {
    Some(bootstrap) -> buffer_bootstrap(cell, state, bootstrap, payload)
    None ->
      case state.phase {
        Ready(_, _) ->
          case json.parse(payload, socket.operation_envelopes_decoder()) {
            Error(_) -> fail(cell, "malformed op payload")
            Ok(message) -> apply_received_operations(cell, message.ops)
          }
        Connecting | Reconnecting(_) | SuspendedPendingTree(_, _) | Failed(_) ->
          Nil
      }
  }
}

@target(javascript)
fn apply_received_operations(
  cell: Cell(State),
  operations: List(wire.SequencedEnvelope),
) -> Nil {
  let state = cell_get(cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case apply_operations(core, operations) {
        Ok(#(core, events, resolutions, runtime_events, request_from, released)) -> {
          let #(state, outcomes) = take_outcome_waiters(state, resolutions)
          let #(state, summary_outcomes) =
            take_runtime_outcomes(state, runtime_events)
          // Commit the new core before fan-out (see fan_out's contract).
          case resubmit_at {
            Some(checkpoint) -> {
              cell_set(cell, state)
              settle_reconnect(cell, core, checkpoint)
            }
            None -> cell_set(cell, State(..state, phase: Ready(core, None)))
          }
          list.each(outcomes, fn(outcome) {
            observe("operation outcome", outcome)
          })
          list.each(summary_outcomes, fn(outcome) {
            observe("runtime outcome", outcome)
          })
          fan_out_scoped(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            runtime_core.scope_tree_events(core, events),
          )
          use <- bool.guard(
            !session_current(cell, state.bootstrap_generation),
            Nil,
          )
          maybe_request_operations(state.channel, request_from)
          use <- bool.guard(
            !session_current(cell, state.bootstrap_generation),
            Nil,
          )
          case resubmit_at {
            // Mid-reconnect these are already in the in-flight queue, and
            // `settle_reconnect` restamps that whole queue with fresh
            // client sequence numbers and sends it. Sending them here as
            // well puts two copies of each on the wire; the server
            // sequences both and the stale ack fails the FIFO match.
            Some(_) -> Nil
            None -> queue_outbound(cell, released)
          }
          case resubmit_at {
            Some(_) -> Nil
            None ->
              case cell_get(cell).phase {
                Ready(current, _) -> arm_summary(cell, current)
                _ -> Nil
              }
          }
        }
        Error(runtime_core.UnsupportedJsonOtHistory(_, _, _) as core_error)
        | Error(
            runtime_core.ChannelBoundaryFailed(channel.UnsupportedOtWindow(_)) as core_error,
          )
        | Error(runtime_core.UnsupportedJsonOtSubmission(_, _) as core_error) -> {
          let reason =
            "sequenced op processing failed: "
            <> string.inspect(core_error)
            <> "; preserve the checkpoint and history; request owner-approved recovery and a coordinated client update"
          cell_set(
            cell,
            State(
              ..discard_pending_outbound(state),
              phase: SuspendedPendingTree(core, reason),
              channel: None,
            ),
          )
          fail(cell, reason)
          notify_session_lost(cell, state.phase)
          case state.channel {
            Some(channel) -> channel.close()
            None -> Nil
          }
        }
        Error(core_error) ->
          fail(
            cell,
            "sequenced op processing failed: " <> string.inspect(core_error),
          )
      }
    // Operations before a connected session (or while reconnecting) carry no
    // state we can trust; ignore them.
    Connecting | Reconnecting(_) | SuspendedPendingTree(_, _) | Failed(_) -> Nil
  }
}

@target(javascript)
fn on_nack(cell: Cell(State), payload: String) -> Nil {
  case json.parse(payload, socket.nacks_decoder()) {
    Error(_) -> fail(cell, "malformed nack payload")
    Ok(nacks) ->
      case list.any(nacks, nack_is_fatal) {
        True -> fail(cell, "fatal nack from server")
        False -> {
          let state = cell_get(cell)
          case state.phase, state.channel {
            Ready(core, _), Some(channel) -> {
              let phase = Reconnecting(core)
              cell_set(
                cell,
                State(..discard_pending_outbound(state), phase: phase),
              )
              notify_session_lost(cell, state.phase)
              channel.drop()
            }
            Ready(_, _), None
            | Connecting, _
            | Reconnecting(_), _
            | SuspendedPendingTree(_, _), _
            | Failed(_), _
            -> Nil
          }
        }
      }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// State machine helpers (ported from the erlang runtime)
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
fn settle_reconnect(
  cell: Cell(State),
  core: runtime_core.Core,
  checkpoint: Int,
) -> Nil {
  let state = cell_get(cell)
  case runtime_core.reconnect_ready(core, checkpoint) {
    True -> {
      case runtime_core.resubmit(runtime_core.go_live(core)) {
        Ok(#(core, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, None)))
          queue_outbound(cell, outbound)
          case cell_get(cell).phase {
            Ready(_, None) -> fire_ready(cell, Ok(Nil))
            _ -> Nil
          }
        }
        Error(error) ->
          case runtime_core.has_pending_tree(core) {
            True -> {
              cell_set(
                cell,
                State(
                  ..state,
                  phase: SuspendedPendingTree(core, string.inspect(error)),
                ),
              )
              fire_ready(cell, Error(string.inspect(error)))
            }
            False -> fail(cell, string.inspect(error))
          }
      }
    }
    False ->
      cell_set(cell, State(..state, phase: Ready(core, Some(checkpoint))))
  }
}

@target(javascript)
fn reconnect_deadline(cell: Cell(State), client_id: String) -> Nil {
  let state = cell_get(cell)
  case state.phase {
    Ready(core, Some(_)) if core.client_id == client_id ->
      case runtime_core.reconnect_barrier_active(core) {
        True -> {
          let reason = "Reconnect timed out before the old session closed."
          cell_set(
            cell,
            State(..state, phase: SuspendedPendingTree(core, reason)),
          )
          fail(cell, reason)
        }
        False -> Nil
      }
    _ -> Nil
  }
}

@target(javascript)
fn apply_operations(
  core: runtime_core.Core,
  operations: List(wire.SequencedEnvelope),
) -> Result(
  #(
    runtime_core.Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(runtime_core.RuntimeEvent),
    Option(Int),
    List(wire.OutboundOperation),
  ),
  runtime_core.CoreError,
) {
  do_apply_operations(core, operations, [], [], [], None, [])
}

@target(javascript)
fn do_apply_operations(
  core: runtime_core.Core,
  operations: List(wire.SequencedEnvelope),
  events: List(List(#(String, ChannelEvent))),
  resolutions: List(List(#(String, Resolution))),
  runtime_events: List(List(runtime_core.RuntimeEvent)),
  request_from: Option(Int),
  released: List(wire.OutboundOperation),
) -> Result(
  #(
    runtime_core.Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(runtime_core.RuntimeEvent),
    Option(Int),
    List(wire.OutboundOperation),
  ),
  runtime_core.CoreError,
) {
  case operations {
    [] ->
      Ok(#(
        core,
        list.reverse(events) |> list.flatten,
        list.reverse(resolutions) |> list.flatten,
        list.reverse(runtime_events) |> list.flatten,
        request_from,
        released,
      ))
    [operation, ..rest] ->
      case runtime_core.handle_envelope(core, operation) {
        Ok(#(core, ingested)) ->
          do_apply_operations(
            core,
            rest,
            [ingested.events, ..events],
            [ingested.resolutions, ..resolutions],
            [ingested.runtime_events, ..runtime_events],
            option.or(request_from, ingested.request_operations_from),
            list.append(released, ingested.outbound),
          )
        Error(core_error) -> Error(core_error)
      }
  }
}

@target(javascript)
fn take_runtime_outcomes(
  state: State,
  events: List(runtime_core.RuntimeEvent),
) -> #(State, List(fn() -> Nil)) {
  list.fold(events, #(state, []), fn(acc, event) {
    let #(state, outcomes) = acc
    case state.pending_summary, event {
      _, runtime_core.AliasSettled(store_id, alias, outcome) -> {
        let key = #(store_id, alias)
        let waiters = dict.get(state.alias_waiters, key) |> result.unwrap([])
        #(
          State(..state, alias_waiters: dict.delete(state.alias_waiters, key)),
          list.append(
            outcomes,
            list.map(waiters, fn(resolve) { fn() { resolve(Ok(outcome)) } }),
          ),
        )
      }
      Some(pending),
        runtime_core.SummaryProposalSequenced(
          Some(client_id),
          client_sequence_number,
          sequence_number,
        )
        if client_id == pending.client_id
        && client_sequence_number == pending.client_sequence_number
      -> #(
        State(
          ..state,
          pending_summary: Some(
            PendingSummary(
              ..pending,
              proposal_sequence_number: Some(sequence_number),
            ),
          ),
        ),
        outcomes,
      )
      Some(pending), runtime_core.SummaryPublished(sequence_number, version_id)
        if pending.proposal_sequence_number == Some(sequence_number)
      -> #(State(..state, pending_summary: None), [
        fn() {
          pending.cancel_deadline()
          pending.resolve(Ok(version_id))
        },
        ..outcomes
      ])
      Some(pending), runtime_core.SummaryRejected(sequence_number, reason)
        if pending.proposal_sequence_number == Some(sequence_number)
      -> #(State(..state, pending_summary: None), [
        fn() {
          pending.cancel_deadline()
          pending.resolve(Error(reason))
        },
        ..outcomes
      ])
      _, _ -> #(state, outcomes)
    }
  })
}

@target(javascript)
fn register_claim_waiter(
  cell: Cell(State),
  address: String,
  key: String,
  resolve_outcome: fn(claims_kernel.ClaimOutcome) -> Nil,
  immediate_outcome: Option(claims_kernel.ClaimOutcome),
) -> Nil {
  let state = cell_get(cell)
  case immediate_outcome {
    Some(outcome) -> {
      observe("claim outcome", fn() { resolve_outcome(outcome) })
    }
    None ->
      cell_set(
        cell,
        State(
          ..state,
          claim_waiters: dict.insert(
            state.claim_waiters,
            #(address, key),
            resolve_outcome,
          ),
        ),
      )
  }
}

@target(javascript)
fn take_outcome_waiters(
  state: State,
  resolutions: List(#(String, Resolution)),
) -> #(State, List(fn() -> Nil)) {
  let #(state, callbacks) =
    list.fold(resolutions, #(state, []), fn(acc, item) {
      let #(state, callbacks) = acc
      let #(address, resolution) = item
      case resolution {
        ClaimResolved(key, outcome) ->
          case dict.get(state.claim_waiters, #(address, key)) {
            Ok(resolve_outcome) -> {
              #(
                State(
                  ..state,
                  claim_waiters: dict.delete(state.claim_waiters, #(
                    address,
                    key,
                  )),
                ),
                [fn() { resolve_outcome(outcome) }, ..callbacks],
              )
            }
            Error(_) -> acc
          }
        AcquireResolved(acquire_id, outcome) ->
          case dict.get(state.acquire_waiters, #(address, acquire_id)) {
            Ok(resolve_outcome) -> #(
              State(
                ..state,
                acquire_waiters: dict.delete(state.acquire_waiters, #(
                  address,
                  acquire_id,
                )),
              ),
              [fn() { resolve_outcome(outcome) }, ..callbacks],
            )
            Error(_) -> acc
          }
      }
    })
  #(state, list.reverse(callbacks))
}

@target(javascript)
fn abort_pending_summary(state: State) -> Nil {
  case state.pending_summary {
    None -> Nil
    Some(pending) -> {
      pending.cancel_deadline()
      observe("summary publication", fn() {
        pending.resolve(Error("summary publication was interrupted"))
      })
    }
  }
}

@target(javascript)
fn abort_outcome_waiters(state: State) -> Nil {
  dict.values(state.alias_waiters)
  |> list.flatten
  |> list.each(fn(resolve) {
    observe("alias claim aborted", fn() {
      resolve(Error("datastore alias claim was interrupted"))
    })
  })
  dict.values(state.claim_waiters)
  |> list.each(fn(resolve_outcome) {
    observe("claim aborted", fn() { resolve_outcome(claims_kernel.Aborted) })
  })
  dict.values(state.acquire_waiters)
  |> list.each(fn(resolve_outcome) {
    observe("acquire aborted", fn() {
      resolve_outcome(fifo_work_queue_kernel.Aborted)
    })
  })
}

@target(javascript)
fn register_acquire_waiter(
  cell: Cell(State),
  address: String,
  acquire_id: String,
  resolve_outcome: fn(fifo_work_queue_kernel.AcquireOutcome) -> Nil,
  immediate_outcome: Option(fifo_work_queue_kernel.AcquireOutcome),
) -> Nil {
  let state = cell_get(cell)
  case immediate_outcome {
    Some(outcome) -> {
      observe("acquire outcome", fn() { resolve_outcome(outcome) })
    }
    None ->
      cell_set(
        cell,
        State(
          ..state,
          acquire_waiters: dict.insert(
            state.acquire_waiters,
            #(address, acquire_id),
            resolve_outcome,
          ),
        ),
      )
  }
}

@target(javascript)
fn edit(
  cell: Cell(State),
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
) -> Nil {
  let state = cell_get(cell)
  case state.phase {
    Ready(core, resubmit_at) -> {
      case operate(core) {
        // The core refused the edit, for example because the address names
        // another kernel, or because the edit is out of bounds. The runtime
        // drops the edit and changes nothing, because a client library must
        // not panic.
        Error(_) -> Nil
        Ok(#(core, events, outbound)) -> {
          // Commit the new core before fan-out (see fan_out's contract).
          cell_set(cell, State(..state, phase: Ready(core, resubmit_at)))
          // An attachment waits until this JavaScript turn ends.
          // Other operations push immediately. Reconnect keeps both in-flight.
          case resubmit_at {
            None -> queue_outbound(cell, outbound)
            Some(_) -> Nil
          }
          fan_out(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
        }
      }
    }
    Reconnecting(core) -> {
      case operate(core) {
        // The core refused the edit, for example because the address names
        // another kernel, or because the edit is out of bounds. The runtime
        // drops the edit and changes nothing, because a client library must
        // not panic.
        Error(_) -> Nil
        Ok(#(core, events, _outbound)) -> {
          cell_set(cell, State(..state, phase: Reconnecting(core)))
          fan_out(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
        }
      }
    }
    // Edits before ready are dropped (the demo gates edits behind on_ready).
    Connecting | Failed(_) | SuspendedPendingTree(_, _) -> Nil
  }
}

@target(javascript)
fn edit_sequence_crdt_with_result(
  cell: Cell(State),
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
) -> Result(Nil, String) {
  let state = cell_get(cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case operate(core) {
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, resubmit_at)))
          case resubmit_at {
            None -> queue_outbound(cell, outbound)
            Some(_) -> Nil
          }
          fan_out(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
        Error(runtime_core.SequenceCrdtOperationFailed(_, detail))
        | Error(runtime_core.GCounterOperationFailed(_, detail)) ->
          Error(detail)
        Error(error) -> Error(string.inspect(error))
      }
    Reconnecting(core) ->
      case operate(core) {
        Ok(#(core, events, _outbound)) -> {
          cell_set(cell, State(..state, phase: Reconnecting(core)))
          fan_out(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
        Error(runtime_core.SequenceCrdtOperationFailed(_, detail))
        | Error(runtime_core.GCounterOperationFailed(_, detail)) ->
          Error(detail)
        Error(error) -> Error(string.inspect(error))
      }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) ->
      Error("sequence CRDT edit before the document connection is ready")
  }
}

@target(javascript)
fn edit_text_crdt_with_result(
  cell: Cell(State),
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
) -> Result(Nil, String) {
  let state = cell_get(cell)
  case state.phase {
    Ready(core, resubmit_at) ->
      case operate(core) {
        Ok(#(core, events, outbound)) -> {
          cell_set(cell, State(..state, phase: Ready(core, resubmit_at)))
          case resubmit_at {
            None -> queue_outbound(cell, outbound)
            Some(_) -> Nil
          }
          fan_out(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
        Error(runtime_core.TextCrdtOperationFailed(_, detail)) -> Error(detail)
        Error(error) -> Error(string.inspect(error))
      }
    Reconnecting(core) ->
      case operate(core) {
        Ok(#(core, events, _outbound)) -> {
          cell_set(cell, State(..state, phase: Reconnecting(core)))
          fan_out(
            cell,
            state.subscribers,
            state.tree_commit_subscribers,
            events,
          )
          Ok(Nil)
        }
        Error(runtime_core.TextCrdtOperationFailed(_, detail)) -> Error(detail)
        Error(error) -> Error(string.inspect(error))
      }
    Connecting | Failed(_) | SuspendedPendingTree(_, _) ->
      Error("text CRDT edit before the document connection is ready")
  }
}

@target(javascript)
fn read(
  cell: Cell(State),
  default: t,
  extract: fn(runtime_core.Core) -> t,
) -> t {
  case cell_get(cell).phase {
    Ready(core, _) -> extract(core)
    Reconnecting(core) | SuspendedPendingTree(core, _) -> extract(core)
    Connecting | Failed(_) -> default
  }
}

@target(javascript)
fn nack_is_fatal(item: Nack(Dynamic)) -> Bool {
  case item.content.error_type {
    nack.InvalidScopeError -> True
    nack.LimitExceededError -> True
    nack.ThrottlingError | nack.BadRequestError -> item.content.code == 413
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// IO helpers
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
fn push_connect(
  channel: TransportHandle,
  connect_message: ConnectMessage,
  last_seen: Option(Int),
) -> Nil {
  push_json(
    channel,
    "connect_document",
    socket.encode_connect_document(connect_message, last_seen),
  )
}

@target(javascript)
fn maybe_request_operations(
  channel: Option(TransportHandle),
  request_from: Option(Int),
) -> Nil {
  case channel, request_from {
    Some(channel), Some(from) ->
      push_json(
        channel,
        "requestOps",
        socket.encode_request_operations(from: from),
      )
    _, _ -> Nil
  }
}

@target(javascript)
fn queue_outbound(
  cell: Cell(State),
  outbound: List(wire.OutboundOperation),
) -> Nil {
  let state = cell_get(cell)
  case state.phase, outbound {
    _, [] -> Nil
    Ready(core, None), _ -> {
      case
        state.pending_outbound != []
        && !runtime_core.outbound_contexts_compatible(
          state.pending_outbound,
          outbound,
        )
      {
        True -> {
          flush_outbound(cell)
          queue_outbound(cell, outbound)
        }
        False -> {
          let defer =
            state.pending_outbound != []
            || runtime_core.outbound_has_attachment(outbound)
            |> result.unwrap(False)
          case defer {
            False -> send_outbound(state.channel, core.client_id, outbound)
            True -> {
              let arm = !state.outbound_flush_armed
              cell_set(
                cell,
                State(
                  ..state,
                  pending_outbound: list.append(
                    state.pending_outbound,
                    outbound,
                  ),
                  outbound_flush_armed: True,
                ),
              )
              case arm {
                False -> Nil
                True -> {
                  let _ =
                    state.scheduler.schedule(fn() { flush_outbound(cell) }, 0)
                  Nil
                }
              }
            }
          }
        }
      }
    }
    _, _ -> Nil
  }
}

@target(javascript)
fn discard_pending_outbound(state: State) -> State {
  State(..state, pending_outbound: [], outbound_flush_armed: False)
}

@target(javascript)
fn flush_outbound(cell: Cell(State)) -> Nil {
  let state = cell_get(cell)
  let pending = state.pending_outbound
  let cleared =
    State(..state, pending_outbound: [], outbound_flush_armed: False)
  case state.phase, pending {
    _, [] -> cell_set(cell, cleared)
    Ready(core, None), _ ->
      case runtime_core.coalesce_outbound_operations(core, pending) {
        Error(error) ->
          cell_set(cell, State(..cleared, phase: Failed(string.inspect(error))))
        Ok(#(core, outbound)) -> {
          cell_set(cell, State(..cleared, phase: Ready(core, None)))
          send_outbound(state.channel, core.client_id, outbound)
        }
      }
    _, _ -> cell_set(cell, cleared)
  }
}

@target(javascript)
fn send_outbound(
  channel: Option(TransportHandle),
  client_id: String,
  outbound: List(wire.OutboundOperation),
) -> Nil {
  case channel, outbound {
    _, [] -> Nil
    Some(channel), _ ->
      list.each(
        list.sized_chunk(outbound, max_operations_per_submission),
        fn(chunk) {
          push_json(
            channel,
            "submitOp",
            socket.encode_submit_operation(client_id, [chunk]),
          )
        },
      )
    None, _ -> Nil
  }
}

@target(javascript)
fn push_json(channel: TransportHandle, event: String, payload: Json) -> Nil {
  channel.push(event, payload)
}

@target(javascript)
/// Derive the base HTTP or HTTPS URL for the git-storage calls, from the
/// Phoenix socket URL. For example,
/// `ws://localhost:4000/socket/websocket?vsn=2.0.0` gives
/// `http://localhost:4000`. A `wss` scheme gives `https`, and every other
/// scheme gives `http`.
fn http_base_from_socket_url(url: String) -> String {
  case uri.parse(url) {
    Ok(parsed) -> {
      let scheme = case parsed.scheme {
        Some("wss") | Some("https") -> "https"
        _ -> "http"
      }
      let host = option.unwrap(parsed.host, "localhost")
      let port = case parsed.port {
        Some(p) -> ":" <> int.to_string(p)
        None -> ""
      }
      scheme <> "://" <> host <> port
    }
    Error(_) -> url
  }
}

@target(javascript)
/// Route each event to the subscribers that registered for the channel address
/// on that event.
///
/// The contract for a caller: write the new core into the cell before this
/// fan-out. A handler that reads the map during the event thus sees the state
/// that the runtime applied. That rule holds for a local edit, a remote
/// operation, and a reconnect.
///
/// The `subscribers` argument is one snapshot. Unsubscribing an ordinary DDS
/// callback affects the next fan-out. Tree callbacks can cancel later callbacks
/// in the current snapshot.
fn fan_out(
  cell: Cell(State),
  subscribers: List(Subscriber),
  tree_commit_subscribers: List(TreeCommitSubscriber),
  events: List(#(String, ChannelEvent)),
) -> Nil {
  fan_out_scoped(
    cell,
    subscribers,
    tree_commit_subscribers,
    list.map(events, fn(event) {
      #(event.0, tree_types.DocumentCheckout, event.1)
    }),
  )
}

@target(javascript)
fn fan_out_scoped(
  cell: Cell(State),
  subscribers: List(Subscriber),
  tree_commit_subscribers: List(TreeCommitSubscriber),
  events: List(runtime_core.ScopedTreeEvent),
) -> Nil {
  let deferred_settlements = transport_js.new_cell([])
  list.each(events, fn(event) {
    let #(address, selector, event) = event
    case event {
      channel.TreeCommitApplied(revision, kind, local, revertible) ->
        fan_out_tree_commit(
          cell,
          deferred_settlements,
          tree_commit_subscribers,
          address,
          selector,
          revision,
          kind,
          local,
          revertible,
        )
      channel.TreeCommitSettled(revision, outcome) ->
        settle_tree_commit(
          cell,
          deferred_settlements,
          address,
          selector,
          revision,
          outcome,
        )
      _ -> {
        list.each(subscribers, fn(subscriber) {
          let subscription_is_live = case event {
            channel.TreeEvent(_) -> subscriber_registered(cell, subscriber.id)
            _ -> True
          }
          case
            subscriber.address == address
            && subscriber.selector == selector
            && tree_scope_live(cell, address, selector)
            && subscription_is_live
          {
            True ->
              observe("subscriber " <> subscriber.id <> " at " <> address, fn() {
                subscriber.handler(event)
              })
            False -> Nil
          }
        })
        case event {
          channel.TreeEvent(change) ->
            fan_out_tree_change(
              cell,
              tree_commit_subscribers,
              address,
              selector,
              change,
            )
          _ -> Nil
        }
      }
    }
  })
  transport_js.get_cell(deferred_settlements)
  |> list.reverse
  |> list.each(fn(callback) { callback() })
}

@target(javascript)
fn fan_out_tree_change(
  cell: Cell(State),
  subscribers: List(TreeCommitSubscriber),
  address: String,
  selector: tree_types.CheckoutSelector,
  event: tree_kernel.TreeEvent,
) -> Nil {
  let state = cell_get(cell)
  let previous = state.tree_change_deliveries
  cell_set(cell, State(..state, tree_change_deliveries: [address, ..previous]))
  list.each(subscribers, fn(subscriber) {
    case subscriber.handler {
      ChangeHandler(handler) ->
        case
          subscriber.address == address
          && subscriber.selector == selector
          && tree_scope_live(cell, address, selector)
          && tree_commit_subscriber_registered(cell, subscriber.id)
        {
          True ->
            observe(
              "tree change subscriber " <> subscriber.id <> " at " <> address,
              fn() { handler(event) },
            )
          False -> Nil
        }
      CommitHandler(_) -> Nil
    }
  })
  let state = cell_get(cell)
  cell_set(cell, State(..state, tree_change_deliveries: previous))
}

@target(javascript)
fn fan_out_tree_commit(
  cell: Cell(State),
  deferred_settlements: Cell(List(fn() -> Nil)),
  subscribers: List(TreeCommitSubscriber),
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  kind: tree_types.TreeCommitKind,
  local: Bool,
  revertible: Bool,
) -> Nil {
  case local {
    True -> Nil
    False -> {
      let state = cell_get(cell)
      cell_set(
        cell,
        State(
          ..state,
          tree_commit_deliveries: dict.insert(
            state.tree_commit_deliveries,
            #(address, selector, revision),
            AwaitingTreeCommitDelivery,
          ),
        ),
      )
    }
  }
  let active = transport_js.new_cell(True)
  let acquired = transport_js.new_cell(False)
  let get_revertible = case local && revertible {
    True ->
      Some(fn() {
        use _ <- result.try(
          case transport_js.get_cell(active), transport_js.get_cell(acquired) {
            False, _ ->
              Error(tree_error.RuntimeFailure(
                "tree revertible factory is no longer active",
              ))
            True, True ->
              Error(tree_error.RuntimeFailure(
                "tree revertible was already acquired",
              ))
            True, False -> Ok(Nil)
          },
        )
        let state = cell_get(cell)
        use core <- result.try(
          core_from_phase(state.phase)
          |> option.to_result(tree_error.ClosedRuntime),
        )
        use #(core, id) <- result.try(
          runtime_core.retain_tree_revertible_on(
            core,
            address,
            selector,
            revision,
            kind,
          )
          |> result.map_error(runtime_core.live_core_error),
        )
        transport_js.set_cell(acquired, True)
        cell_set(
          cell,
          State(..state, phase: phase_with_core(state.phase, core)),
        )
        Ok(TreeRevertible(Runtime(cell), address, selector, id, revision))
      })
    False -> None
  }
  let on_settled = case local {
    True ->
      Some(fn(callback) {
        use _ <- result.try(case transport_js.get_cell(active) {
          True -> Ok(Nil)
          False ->
            Error(tree_error.RuntimeFailure(
              "tree settlement registration is no longer active",
            ))
        })
        let state = cell_get(cell)
        use _ <- result.try(
          case
            state.phase,
            dict.get(state.tree_commit_deliveries, #(
              address,
              selector,
              revision,
            ))
          {
            Ready(_, _), Ok(_) | Reconnecting(_), Ok(_) -> Ok(Nil)
            _, _ ->
              Error(tree_error.RuntimeFailure(
                "tree settlement registration is no longer active",
              ))
          },
        )
        let key = #(address, selector, revision)
        let callbacks = case dict.get(state.tree_commit_settlements, key) {
          Ok(callbacks) -> callbacks
          Error(_) -> []
        }
        cell_set(
          cell,
          State(
            ..state,
            tree_commit_settlements: dict.insert(
              state.tree_commit_settlements,
              key,
              list.append(callbacks, [callback]),
            ),
          ),
        )
        Ok(Nil)
      })
    False -> None
  }
  let event = TreeCommitEvent(kind, local, get_revertible, on_settled)
  list.each(subscribers, fn(subscriber) {
    case
      subscriber.address == address
      && subscriber.selector == selector
      && tree_scope_live(cell, address, selector)
      && tree_commit_subscriber_registered(cell, subscriber.id)
    {
      True ->
        observe(
          "tree commit subscriber " <> subscriber.id <> " at " <> address,
          fn() {
            case subscriber.handler {
              CommitHandler(handler) -> handler(event)
              ChangeHandler(_) -> Nil
            }
          },
        )
      False -> Nil
    }
  })
  transport_js.set_cell(active, False)
  let state = cell_get(cell)
  let key = #(address, selector, revision)
  case dict.get(state.tree_commit_deliveries, key) {
    Error(_) -> Nil
    Ok(AwaitingTreeCommitDelivery) ->
      cell_set(
        cell,
        State(
          ..state,
          tree_commit_deliveries: dict.delete(state.tree_commit_deliveries, key),
        ),
      )
    Ok(EarlyTreeCommitSettlement(outcome)) -> {
      cell_set(
        cell,
        State(
          ..state,
          tree_commit_deliveries: dict.delete(state.tree_commit_deliveries, key),
        ),
      )
      settle_tree_commit(
        cell,
        deferred_settlements,
        address,
        selector,
        revision,
        outcome,
      )
    }
  }
}

@target(javascript)
fn settle_tree_commit(
  cell: Cell(State),
  deferred_settlements: Cell(List(fn() -> Nil)),
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  outcome: tree_types.TreeCommitOutcome,
) -> Nil {
  let state = cell_get(cell)
  let key = #(address, selector, revision)
  case dict.get(state.tree_commit_deliveries, key) {
    Ok(AwaitingTreeCommitDelivery) ->
      cell_set(
        cell,
        State(
          ..state,
          tree_commit_deliveries: dict.insert(
            state.tree_commit_deliveries,
            key,
            EarlyTreeCommitSettlement(outcome),
          ),
        ),
      )
    Ok(EarlyTreeCommitSettlement(_)) -> Nil
    Error(_) ->
      case dict.get(state.tree_commit_settlements, key) {
        Error(_) -> Nil
        Ok(callbacks) -> {
          cell_set(
            cell,
            State(
              ..state,
              tree_commit_settlements: dict.delete(
                state.tree_commit_settlements,
                key,
              ),
              tree_commit_deliveries: dict.delete(
                state.tree_commit_deliveries,
                key,
              ),
            ),
          )
          list.each(callbacks, fn(callback) {
            transport_js.set_cell(deferred_settlements, [
              fn() {
                case tree_scope_live(cell, address, selector) {
                  True ->
                    observe("tree commit settlement", fn() { callback(outcome) })
                  False -> Nil
                }
              },
              ..transport_js.get_cell(deferred_settlements)
            ])
          })
        }
      }
  }
}

@target(javascript)
fn prime_tree_commit_deliveries(
  cell: Cell(State),
  events: List(#(String, ChannelEvent)),
) -> Nil {
  let state = cell_get(cell)
  let deliveries =
    list.fold(events, state.tree_commit_deliveries, fn(deliveries, event) {
      case event.1 {
        channel.TreeCommitApplied(revision, _, True, _) ->
          dict.insert(
            deliveries,
            #(event.0, tree_types.DocumentCheckout, revision),
            AwaitingTreeCommitDelivery,
          )
        _ -> deliveries
      }
    })
  cell_set(cell, State(..state, tree_commit_deliveries: deliveries))
}

@target(javascript)
fn prime_scoped_tree_commit_deliveries(
  cell: Cell(State),
  events: List(runtime_core.ScopedTreeEvent),
) -> Nil {
  let state = cell_get(cell)
  let deliveries =
    list.fold(events, state.tree_commit_deliveries, fn(deliveries, event) {
      case event.2 {
        channel.TreeCommitApplied(revision, _, True, _) ->
          dict.insert(
            deliveries,
            #(event.0, event.1, revision),
            AwaitingTreeCommitDelivery,
          )
        _ -> deliveries
      }
    })
  cell_set(cell, State(..state, tree_commit_deliveries: deliveries))
}

@target(javascript)
fn prime_selector_deliveries(
  cell: Cell(State),
  events: List(runtime_core.ScopedTreeEvent),
  selector: tree_types.CheckoutSelector,
) -> Nil {
  let state = cell_get(cell)
  let deliveries =
    list.fold(events, state.tree_commit_deliveries, fn(deliveries, event) {
      case event.2 {
        channel.TreeCommitApplied(revision, _, True, _) ->
          dict.insert(
            deliveries,
            #(event.0, selector, revision),
            AwaitingTreeCommitDelivery,
          )
        _ -> deliveries
      }
    })
  cell_set(cell, State(..state, tree_commit_deliveries: deliveries))
}

@target(javascript)
fn release_selector_deliveries(
  cell: Cell(State),
  events: List(runtime_core.ScopedTreeEvent),
  selector: tree_types.CheckoutSelector,
) -> Nil {
  let deferred = transport_js.new_cell([])
  list.each(events, fn(event) {
    case event.2 {
      channel.TreeCommitApplied(revision, _, True, _) -> {
        let state = cell_get(cell)
        let key = #(event.0, selector, revision)
        case dict.get(state.tree_commit_deliveries, key) {
          Ok(EarlyTreeCommitSettlement(outcome)) -> {
            cell_set(
              cell,
              State(
                ..state,
                tree_commit_deliveries: dict.delete(
                  state.tree_commit_deliveries,
                  key,
                ),
              ),
            )
            settle_tree_commit(
              cell,
              deferred,
              event.0,
              selector,
              revision,
              outcome,
            )
          }
          Ok(AwaitingTreeCommitDelivery) ->
            cell_set(
              cell,
              State(
                ..state,
                tree_commit_deliveries: dict.delete(
                  state.tree_commit_deliveries,
                  key,
                ),
              ),
            )
          Error(_) -> Nil
        }
      }
      _ -> Nil
    }
  })
  transport_js.get_cell(deferred)
  |> list.reverse
  |> list.each(fn(callback) { callback() })
}

@target(javascript)
fn require_no_tree_delivery(
  state: State,
  address: String,
) -> Result(Nil, String) {
  case
    list.contains(state.tree_change_deliveries, address)
    || {
      dict.keys(state.tree_commit_deliveries)
      |> list.any(fn(key) { key.0 == address })
    }
  {
    True -> Error("tree operation is not allowed during commit delivery")
    False -> Ok(Nil)
  }
}

@target(javascript)
fn tree_scope_live(
  cell: Cell(State),
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Bool {
  case core_from_phase(cell_get(cell).phase), selector {
    None, _ -> False
    Some(_), tree_types.DocumentCheckout -> True
    Some(core), tree_types.LocalCheckout(_) ->
      runtime_core.tree_branch_status(core, address, selector)
      == runtime_core.BranchValid
  }
}

@target(javascript)
fn subscriber_registered(cell: Cell(State), id: String) -> Bool {
  cell_get(cell).subscribers
  |> list.any(fn(subscriber) { subscriber.id == id })
}

@target(javascript)
fn tree_commit_subscriber_registered(cell: Cell(State), id: String) -> Bool {
  cell_get(cell).tree_commit_subscribers
  |> list.any(fn(subscriber) { subscriber.id == id })
}

@target(javascript)
fn core_from_phase(phase: Phase) -> Option(runtime_core.Core) {
  case phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      Some(core)
    Connecting | Failed(_) -> None
  }
}

@target(javascript)
fn phase_with_core(phase: Phase, core: runtime_core.Core) -> Phase {
  case phase {
    Ready(_, resubmit_at) -> Ready(core, resubmit_at)
    Reconnecting(_) -> Reconnecting(core)
    SuspendedPendingTree(_, reason) -> SuspendedPendingTree(core, reason)
    Connecting -> Connecting
    Failed(reason) -> Failed(reason)
  }
}

@target(javascript)
/// Send an inbound ephemeral `signal` broadcast to the ripple subscribers. The
/// wire event is the `"signal"` event of Fluid, and watershed calls it a
/// *ripple*. The function drops a malformed payload and reports nothing,
/// because a ripple is best-effort.
fn on_ripple(cell: Cell(State), payload: String) -> Nil {
  case json.parse(payload, socket.ripple_message_decoder()) {
    Error(_) -> Nil
    Ok(ripple) -> {
      let state = cell_get(cell)
      list.each(state.ripple_subscribers, fn(subscriber) {
        let current = cell_get(cell)
        case
          session_current(cell, state.bootstrap_generation)
          && dict.has_key(current.ephemeral_subscription_ids, subscriber.0)
        {
          True -> observe("ripple subscriber", fn() { subscriber.1(ripple) })
          False -> Nil
        }
      })
    }
  }
}

@target(javascript)
fn notify_presence(cell: Cell(State), frame: PresenceFrame) -> Nil {
  let state = cell_get(cell)
  list.each(state.presence_subscribers, fn(subscriber) {
    let current = cell_get(cell)
    let frame_is_current = case frame {
      PresenceSession(client_id, _) ->
        case current.phase {
          Ready(core, _) -> core.client_id == client_id
          _ -> False
        }
      PresenceSessionLost -> True
      PresenceState(_) | PresenceDiff(_) | PresenceError(_) ->
        session_current(cell, state.bootstrap_generation)
    }
    case
      current.bootstrap_generation == state.bootstrap_generation
      && frame_is_current
      && dict.has_key(current.ephemeral_subscription_ids, subscriber.0)
    {
      True -> observe("presence subscriber", fn() { subscriber.1(frame) })
      False -> Nil
    }
  })
}

@target(javascript)
/// Announce a handshake that settled. The message carries the id and the
/// capability that a driver needs to join.
fn notify_presence_session(cell: Cell(State), core: runtime_core.Core) -> Nil {
  let state = cell_get(cell)
  notify_presence(
    cell,
    PresenceSession(
      client_id: core.client_id,
      presence_v1: socket.supports_feature(
        state.supported_features,
        socket.feature_presence_v1,
      ),
    ),
  )
}

@target(javascript)
/// Announce that a live session ended, and only when one was live. A socket
/// that never reached `Ready`, and a socket that the runtime already knows is
/// closed, both hold no presence. The runtime must not report a lost presence
/// two times.
fn notify_session_lost(cell: Cell(State), previous: Phase) -> Nil {
  case previous {
    Ready(_, _) -> notify_presence(cell, PresenceSessionLost)
    Connecting | Reconnecting(_) | SuspendedPendingTree(_, _) | Failed(_) -> Nil
  }
}

@target(javascript)
fn fail(cell: Cell(State), reason: String) -> Nil {
  let state = cell_get(cell)
  let phase = case state.phase {
    Ready(core, _) | Reconnecting(core) ->
      case runtime_core.has_pending_tree(core) {
        True -> SuspendedPendingTree(core, reason)
        False -> Failed(reason)
      }
    SuspendedPendingTree(core, _) -> SuspendedPendingTree(core, reason)
    Connecting | Failed(_) -> Failed(reason)
  }
  cell_set(
    cell,
    State(
      ..state,
      phase: phase,
      claim_waiters: dict.new(),
      alias_waiters: dict.new(),
      acquire_waiters: dict.new(),
      pending_summary: None,
      bootstrap: None,
      bootstrap_generation: state.bootstrap_generation + 1,
    ),
  )
  abort_outcome_waiters(state)
  abort_pending_summary(state)
  fire_ready(cell, Error(reason))
  notify_session_lost(cell, state.phase)
}

@target(javascript)
/// Run the `on_ready` callback exactly one time.
fn fire_ready(cell: Cell(State), result: Result(Nil, String)) -> Nil {
  let state = cell_get(cell)
  case state.ready_fired {
    True -> Nil
    False -> {
      cell_set(cell, State(..state, ready_fired: True))
      observe("on_ready", fn() { state.on_ready(result) })
    }
  }
}

@target(javascript)
fn observe(context: String, callback: fn() -> Nil) -> Nil {
  case callback_js.capture(callback) {
    Ok(Nil) -> Nil
    Error(reason) ->
      callback_js.report("sequenced runtime " <> context <> ": " <> reason)
  }
}

@target(javascript)
fn session_current(cell: Cell(State), generation: Int) -> Bool {
  let state = cell_get(cell)
  case state.phase {
    Ready(_, _) -> state.bootstrap_generation == generation
    _ -> False
  }
}

@target(javascript)
fn cell_get(cell: Cell(State)) -> State {
  transport_js.get_cell(cell)
}

@target(javascript)
fn cell_set(cell: Cell(State), state: State) -> Nil {
  transport_js.set_cell(cell, state)
}

@target(javascript)
pub fn create_mv_register(runtime: Runtime) -> Result(String, String) {
  create_channel(runtime, channel.InitMvRegister, "create_mv_register")
}

@target(javascript)
pub fn mv_register_set(
  runtime: Runtime,
  address: String,
  value: String,
) -> Nil {
  edit(runtime.cell, fn(core) {
    runtime_core.mv_register_set(core, address, value)
  })
}

@target(javascript)
pub fn mv_register_values(
  runtime: Runtime,
  address: String,
) -> Result(List(String), Nil) {
  read(runtime.cell, Error(Nil), runtime_core.mv_register_values(_, address))
}
