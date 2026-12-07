//// Runtime actor: one per document connection.
////
//// This actor owns the `runtime_core` state, which holds the kernels, and the
//// list of subscribers. A dedicated receiver process owns the aquamarine
//// channel, because the transport delivers only to the process that opened it.
//// That receiver forwards every inbound frame to this actor. The actor itself
//// can push safely.
////
//// Resilience (M4):
////
//// - **Gaps.** `runtime_core` buffers an operation that arrives out of order,
////   and it asks this actor to send a `requestOps` frame for an in-band
////   catch-up. The buffer empties as it fills.
//// - **Reconnect.** A channel that closes in the middle of a session, or a
////   nack that permits a retry, causes a rejoin and a new handshake with a new
////   client id. The handshake sends `lastSeenSequenceNumber`, so the server
////   pushes the delta only. The actor reconciles the old operations that are
////   still in flight against the catch-up stream, and it resubmits the
////   remainder with new CSN values after it reaches the reconnect checkpoint.
////   The actor applies an edit from the connecting interval optimistically,
////   and it delays the push of that edit to the same resubmit.
////   A pending tree edit keeps its core and compressor. The actor waits for
////   the old session to leave before it resubmits unaccepted tree edits.
//// - **Nacks.** A fatal nack suspends sends and retains the accepted core.
////   Every other nack causes a reconnect and a reconcile.
//// - **Heartbeat.** A periodic `noop` frame advances the MSN of the server
////   while the client is idle.
////
//// Server, transport, and decode failures report an explicit connection state.
//// A suspended runtime retains its core for reads and checkpoint export.
//// Summary HTTP and ordinary callbacks run in owned processes. Actor exit
//// cancels their work and closes the default receiver and its socket.

@target(erlang)
import gleam/dict.{type Dict}
@target(erlang)
import gleam/dynamic.{type Dynamic}
@target(erlang)
import gleam/dynamic/decode.{type Decoder}
@target(erlang)
import gleam/erlang/process.{type Subject}
@target(erlang)
import gleam/int
@target(erlang)
import gleam/json.{type Json}
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{type Option, None, Some}
@target(erlang)
import gleam/otp/actor
@target(erlang)
import gleam/result
@target(erlang)
import gleam/string

@target(erlang)
import aquamarine
@target(erlang)
import aquamarine/channel.{type Channel} as aquamarine_channel
@target(erlang)
import aquamarine/phoenix
@target(erlang)
import aquamarine/transport as aquamarine_tx
@target(erlang)
import gluegun/connection as gun_connection
@target(erlang)
import gluegun/message as gun_message
@target(erlang)
import gluegun/websocket
@target(erlang)
import watershed/beam_work

@target(erlang)
import spillway/message.{type ConnectMessage}
@target(erlang)
import spillway/signals.{type SignalMessage}
@target(erlang)
import spillway/summary.{type SummaryContext}

@target(erlang)
pub fn try_set_alias(
  runtime: Subject(Msg),
  store_id: String,
  alias: String,
) -> Result(container.AliasResult, String) {
  call_runtime(runtime, fn(reply) { TrySetAlias(store_id, alias, reply) })
}

@target(erlang)
pub fn create_data_store(runtime: Subject(Msg)) -> Result(String, String) {
  call_runtime(runtime, CreateDataStore)
}

@target(erlang)
pub fn data_store_root(
  runtime: Subject(Msg),
  store_id: String,
) -> Result(String, String) {
  call_runtime(runtime, fn(reply) { DataStoreRoot(store_id, reply) })
}

@target(erlang)
pub fn create_map_in(
  runtime: Subject(Msg),
  store_id: String,
) -> Result(String, String) {
  call_runtime(runtime, fn(reply) { CreateMapIn(store_id, reply) })
}

@target(erlang)
pub fn set_checked(
  runtime: Subject(Msg),
  address: String,
  key: String,
  value: Json,
) -> Result(Nil, String) {
  call_runtime(runtime, fn(reply) { PutChecked(address, key, value, reply) })
}

@target(erlang)
pub fn delete_checked(
  runtime: Subject(Msg),
  address: String,
  key: String,
) -> Result(Nil, String) {
  call_runtime(runtime, fn(reply) { RemoveChecked(address, key, reply) })
}

@target(erlang)
pub fn create_tree(
  runtime: Subject(Msg),
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
) -> Result(String, String) {
  call_runtime(runtime, fn(reply) {
    CreateTree(stored, initial_root, view, reply)
  })
}

@target(erlang)
pub fn create_tree_in(
  runtime: Subject(Msg),
  store_id: String,
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
) -> Result(String, String) {
  call_runtime(runtime, fn(reply) {
    CreateTreeIn(store_id, stored, initial_root, view, reply)
  })
}

@target(erlang)
fn call_runtime(
  runtime: Subject(Msg),
  sending: fn(Subject(Result(value, String))) -> Msg,
) -> Result(value, String) {
  call_runtime_with_errors(
    runtime,
    sending,
    "document runtime is closed",
    "document runtime request timed out",
  )
}

@target(erlang)
fn call_runtime_with_errors(
  runtime: Subject(Msg),
  sending: fn(Subject(Result(value, error))) -> Msg,
  closed: error,
  timed_out: error,
) -> Result(value, error) {
  use owner <- result.try(
    process.subject_owner(runtime)
    |> result.map_error(fn(_) { closed }),
  )
  let monitor = process.monitor(owner)
  let reply = process.new_subject()
  let selector =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) { Error(closed) })
  process.send(runtime, sending(reply))
  let outcome = process.selector_receive(selector, connect_timeout_milliseconds)
  process.demonitor_process(monitor)
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error(timed_out)
  }
}

@target(erlang)
import spillway/nack.{type Nack}
@target(erlang)
import spillway/types.{WriteMode}

@target(erlang)
import watershed/channel.{
  type ChannelEvent, type ChannelInit, type ChannelType, type Resolution,
  AcquireResolved, ClaimResolved, InitClaims, InitCounter, InitDirectory,
  InitFifoWorkQueue, InitGCounter, InitGSet, InitJsonOt, InitLwwMap,
  InitLwwRegister, InitMap, InitMvRegister, InitOrMap, InitOrSet, InitPactMap,
  InitPnCounter, InitRegisterMap, InitRichTextOt, InitSequenceCrdt,
  InitTaskManager, InitTextCrdt, InitTwoPSet, MapChannel, SequenceCrdtChannel,
  TextCrdtChannel, TreeCommitApplied, TreeCommitSettled, TreeEvent,
  UnsupportedOtWindow,
} as _watershed_channel
@target(erlang)
import watershed/claims_kernel
@target(erlang)
import watershed/container
@target(erlang)
import watershed/fifo_work_queue_kernel
@target(erlang)
import watershed/fluid_ids
@target(erlang)
import watershed/git_storage
@target(erlang)
import watershed/id
@target(erlang)
import watershed/json_ot
@target(erlang)
import watershed/or_map_kernel.{type OrMapMode, type OrMapValue}
@target(erlang)
import watershed/recovery

@target(erlang)
import watershed/pact_map_kernel
@target(erlang)
import watershed/register_map_kernel.{type ReadPolicy}
@target(erlang)
import watershed/rich_text_ot
@target(erlang)
import watershed/runtime_core
@target(erlang)
import watershed/summary_policy
@target(erlang)
import watershed/task_manager_kernel
@target(erlang)
import watershed/text_crdt_kernel
@target(erlang)
import watershed/tree as tree_api
@target(erlang)
import watershed/tree/error as tree_error
@target(erlang)
import watershed/tree/forest
@target(erlang)
import watershed/tree/live_types as tree_live
@target(erlang)
import watershed/tree/node
@target(erlang)
import watershed/tree/schema as tree_schema
@target(erlang)
import watershed/tree/schema_builder as tree_builder
@target(erlang)
import watershed/tree/types as tree_types
@target(erlang)
import watershed/tree_kernel
@target(erlang)
import watershed/wire
@target(erlang)
import watershed/wire/fluid_document
@target(erlang)
import watershed/wire/fluid_summary
@target(erlang)
import watershed/wire/socket
@target(erlang)
import watershed/wire/summary_blob

@target(erlang)
const connect_timeout_milliseconds = 10_000

@target(erlang)
const heartbeat_interval_milliseconds = 30_000

@target(erlang)
const summary_timeout_milliseconds = 9000

@target(erlang)
/// The server nacks a submission of more than 100 operations. Split a resubmit
/// into chunks to stay below that limit.
const max_operations_per_submission = 100

// ─────────────────────────────────────────────────────────────────────────────
// Transport seam
//
// The runtime talks to floodgate through an injectable `Transport` rather than
// calling aquamarine directly. The default transport (`aquamarine_transport`)
// reproduces the historical behavior exactly; the in-memory hub (see
// `watershed/hub`) supplies an alternate transport so app authors can run
// deterministic multi-client tests with no server. Every concrete link type
// (an aquamarine `Channel`, a hub subject) is captured inside the closures of
// a `TransportHandle`, so no connection-specific type leaks into `State`/`Msg`
// or the public facade.
// ─────────────────────────────────────────────────────────────────────────────

@target(erlang)
/// The outbound operations of a live connection. Each function closes over the
/// concrete link, so the runtime holds a `TransportHandle` value and never
/// names the transport that it came from. `push` carries the wire event name
/// and its JSON payload, and reports a send failure. `close` is a deliberate
/// teardown. `drop` forces a reconnect. For the real transport the last two
/// do the same thing.
pub type TransportHandle {
  TransportHandle(
    push: fn(String, Json) -> Result(Nil, String),
    close: fn() -> Nil,
    drop: fn() -> Nil,
  )
}

@target(erlang)
/// How a transport reports its lifecycle and its inbound frames back to the
/// runtime actor. The default transport calls these functions from its receiver
/// process. The hub calls them synchronously at delivery time.
pub type TransportCallbacks {
  TransportCallbacks(
    /// The channel joined and can push now. This callback carries the handle
    /// for every later outbound frame.
    on_ready: fn(TransportHandle) -> Nil,
    /// An inbound frame: the wire event name with its JSON payload. A
    /// transport decodes its own foreign representation into `Json` before it
    /// calls this function, so no foreign value reaches the runtime actor.
    on_event: fn(String, Json) -> Nil,
    /// The first connect or join failed. The runtime treats this event as
    /// fatal.
    on_fail: fn(String) -> Nil,
    /// A ready session closed. The runtime enters its reconnect path.
    on_close: fn(String) -> Nil,
  )
}

@target(erlang)
/// A replaceable connection to a floodgate-shaped server. `connect` opens the
/// link, and it starts whatever process it needs. It then calls the callbacks.
/// It returns immediately, and it never blocks the actor.
pub type Transport {
  Transport(connect: fn(TransportCallbacks) -> Nil)
}

@target(erlang)
pub type ClaimSubmitReply {
  Pending(outcome: Subject(claims_kernel.ClaimOutcome))
  AlreadyClaimed(current_value: Json)
  AlreadyPendingLocally
  WrongChannelType
}

@target(erlang)
pub type TreeRevertibleStatus {
  RevertibleValid
  RevertibleDisposed
}

@target(erlang)
pub opaque type TreeRevertible {
  TreeRevertible(
    runtime: Subject(Msg),
    address: String,
    selector: tree_types.CheckoutSelector,
    id: tree_types.RevertibleId,
    revision: fluid_ids.StableId,
  )
}

@target(erlang)
type TreeRevertibleDisposal {
  TreeRevertibleDisposal(
    revertible: TreeRevertible,
    handler: fn(TreeRevertible) -> Nil,
  )
}

@target(erlang)
pub opaque type SubscriptionToken {
  SubscriptionToken(runtime: Subject(Msg), id: Int)
}

@target(erlang)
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

@target(erlang)
pub type Msg {
  Heartbeat
  ReconnectTimedOut(client_id: String)
  RetryReconnect(generation: Int)
  /// A wake-up from the automatic summarization policy, after a delay that
  /// differs for each client. The message carries no state. The actor makes the
  /// decision again against the core as it is at that moment, so a summary from
  /// a peer that arrives in the window makes this message do nothing.
  MaybeSummarize
  SummaryTimedOut(attempt_id: Int)
  SummaryStored(
    generation: Int,
    attempt_id: Int,
    outcome: Result(String, String),
  )
  OrdinaryDeliveryFinished(generation: Int, event_id: Int)
  OrdinaryScopeActive(
    generation: Int,
    address: String,
    selector: tree_types.CheckoutSelector,
    subscription: Option(Int),
    reply: Subject(Bool),
  )
  /// Install the automatic summarization policy, or clear it. A value of
  /// `None` turns the policy off.
  SetAutoSummary(policy: Option(summary_policy.Policy))
  /// The operations that sequenced after the newest checkpoint that this client
  /// knows about.
  OperationsSinceSummary(reply: Subject(Int))
  // Receiver-process lifecycle
  ChannelReady(generation: Int, channel: TransportHandle)
  ChannelFailed(generation: Int, reason: String)
  Inbound(generation: Int, event: String, payload: Json)
  ChannelClosed(generation: Int, reason: String)
  // Local edits
  Put(address: String, key: String, value: Json)
  PutChecked(
    address: String,
    key: String,
    value: Json,
    reply: Subject(Result(Nil, String)),
  )
  Remove(address: String, key: String)
  RemoveChecked(
    address: String,
    key: String,
    reply: Subject(Result(Nil, String)),
  )
  RemoveAll(address: String)
  IncrementCounter(address: String, amount: Int)
  UpdatePnCounter(address: String, amount: Int)
  IncrementGCounter(
    address: String,
    amount: Int,
    reply: Subject(Result(Nil, String)),
  )
  SetMvRegister(address: String, value: String)
  SetLwwRegister(
    address: String,
    value: String,
    reply: Subject(Result(Nil, String)),
  )
  SetLwwMap(
    address: String,
    key: String,
    value: String,
    reply: Subject(Result(Nil, String)),
  )
  RemoveLwwMap(
    address: String,
    key: String,
    reply: Subject(Result(Nil, String)),
  )
  SetPactMap(address: String, key: String, value: Json)
  DeletePactMap(address: String, key: String)
  AddFifoWorkQueueItem(address: String, value: Json)
  AcquireFifoWorkQueueItem(address: String, reply: Subject(String))
  /// The same as `AcquireFifoWorkQueueItem`, and `outcome` also receives the
  /// consensus result of the acquire when the operation sequences, or
  /// immediately when the channel is detached.
  AcquireFifoWorkQueueItemWithOutcome(
    address: String,
    outcome: Subject(fifo_work_queue_kernel.AcquireOutcome),
    reply: Subject(String),
  )
  CompleteFifoWorkQueueItem(address: String, acquire_id: String)
  ReleaseFifoWorkQueueItem(address: String, acquire_id: String)
  InsertSequenceItem(
    address: String,
    index: Int,
    value: Json,
    reply: Subject(Result(Nil, String)),
  )
  DeleteSequenceItem(
    address: String,
    index: Int,
    reply: Subject(Result(Nil, String)),
  )
  MoveSequenceItem(
    address: String,
    from_index: Int,
    to_index: Int,
    reply: Subject(Result(Nil, String)),
  )
  ReplaceSequenceItem(
    address: String,
    index: Int,
    value: Json,
    reply: Subject(Result(Nil, String)),
  )
  /// Insert `value` at the grapheme `index`, counted from zero. An empty
  /// edit, where `value` is `""`, changes nothing. It succeeds, and it
  /// produces no event and no outbound operation.
  InsertText(
    address: String,
    index: Int,
    value: String,
    reply: Subject(Result(Nil, String)),
  )
  /// Delete the graphemes in `[start, end)`. An empty range changes nothing.
  DeleteRangeText(
    address: String,
    start: Int,
    end: Int,
    reply: Subject(Result(Nil, String)),
  )
  /// Replace the graphemes in `[start, end)` with `value`, as one
  /// collaborative operation. To replace an empty range with `""` changes
  /// nothing.
  ReplaceRangeText(
    address: String,
    start: Int,
    end: Int,
    value: String,
    reply: Subject(Result(Nil, String)),
  )
  /// Append `value` to the end of the text. To append `""` changes nothing.
  AppendText(
    address: String,
    value: String,
    reply: Subject(Result(Nil, String)),
  )
  SubmitJsonOt(address: String, components: json_ot.Operation)
  SubmitRichTextOt(address: String, delta: rich_text_ot.Delta)
  IncrementOrMap(address: String, key: String, amount: Int)
  SetOrMapKey(address: String, key: String, value: String)
  SetMvRegisterOrMapKey(address: String, key: String, value: String)
  RemoveOrMapKey(address: String, key: String)
  AddOrMapMember(
    address: String,
    key: String,
    member: String,
    reply: Subject(Result(Nil, String)),
  )
  RemoveOrMapMember(
    address: String,
    key: String,
    member: String,
    reply: Subject(Result(Nil, String)),
  )
  RemoveOrMapKeyWithResult(
    address: String,
    key: String,
    reply: Subject(Result(Nil, String)),
  )
  AddOrSetElement(address: String, element: String)
  RemoveOrSetElement(address: String, element: String)
  AddGSetElement(address: String, element: String)
  AddTwoPSetElement(address: String, element: String)
  RemoveTwoPSetElement(address: String, element: String)
  WriteRegister(address: String, key: String, value: Json)
  VolunteerTask(
    address: String,
    task_id: String,
    reply: Subject(task_manager_kernel.VolunteerOutcome),
  )
  AbandonTask(address: String, task_id: String)
  CompleteTask(
    address: String,
    task_id: String,
    reply: Subject(Result(Nil, String)),
  )
  ClaimOnce(
    address: String,
    key: String,
    value: Json,
    outcome: Subject(claims_kernel.ClaimOutcome),
    reply: Subject(ClaimSubmitReply),
  )
  CompareAndSetClaim(
    address: String,
    key: String,
    value: Json,
    outcome: Subject(claims_kernel.ClaimOutcome),
    reply: Subject(ClaimSubmitReply),
  )
  /// Create a new detached map channel. It is local only, until a caller
  /// stores its handle into an attached map. The reply carries the address
  /// that the runtime generated.
  CreateMap(reply: Subject(Result(String, String)))
  /// Create a new detached counter channel. The lifecycle is the same as for
  /// `CreateMap`.
  CreateCounter(reply: Subject(Result(String, String)))
  /// Create a new detached PN-counter channel. The lifecycle is the same as
  /// for `CreateMap`.
  CreatePnCounter(reply: Subject(Result(String, String)))
  CreateGCounter(reply: Subject(Result(String, String)))
  CreateMvRegister(reply: Subject(Result(String, String)))
  CreateLwwRegister(reply: Subject(Result(String, String)))
  CreateLwwMap(reply: Subject(Result(String, String)))
  /// Create a new detached PactMap channel, which is a consensus map. The
  /// lifecycle is the same as for `CreateMap`.
  CreatePactMap(reply: Subject(Result(String, String)))
  /// Create a new detached FifoWorkQueue channel. The lifecycle
  /// is the same as for `CreateMap`.
  CreateFifoWorkQueue(reply: Subject(Result(String, String)))
  CreateSequenceCrdt(reply: Subject(Result(String, String)))
  /// Create a new detached text channel. The lifecycle is the same as for
  /// `CreateMap`.
  CreateTextCrdt(reply: Subject(Result(String, String)))
  /// Create a new detached OR-map channel in the requested value mode.
  CreateOrMap(mode: OrMapMode, reply: Subject(Result(String, String)))
  CreateOrSet(reply: Subject(Result(String, String)))
  CreateGSet(reply: Subject(Result(String, String)))
  CreateTwoPSet(reply: Subject(Result(String, String)))
  CreateRegisterMap(reply: Subject(Result(String, String)))
  CreateClaims(reply: Subject(Result(String, String)))
  CreateJsonOt(reply: Subject(Result(String, String)))
  CreateRichTextOt(reply: Subject(Result(String, String)))
  CreateTaskManager(reply: Subject(Result(String, String)))
  CreateDataStore(reply: Subject(Result(String, String)))
  TrySetAlias(
    store_id: String,
    alias: String,
    reply: Subject(Result(container.AliasResult, String)),
  )
  DataStoreRoot(store_id: String, reply: Subject(Result(String, String)))
  CreateMapIn(store_id: String, reply: Subject(Result(String, String)))
  CreateTree(
    stored: tree_schema.StoredSchema,
    initial_root: Option(tree_types.TreeValue),
    view: tree_schema.ViewSchema,
    reply: Subject(Result(String, String)),
  )
  CreateTreeIn(
    store_id: String,
    stored: tree_schema.StoredSchema,
    initial_root: Option(tree_types.TreeValue),
    view: tree_schema.ViewSchema,
    reply: Subject(Result(String, String)),
  )
  /// Whether a channel exists at `address`, attached or detached. A caller
  /// can retry after an error, because an attach from another client can
  /// still be in flight.
  ResolveAddress(address: String, reply: Subject(Result(Nil, String)))
  ResolveHandleAddress(value: Json, reply: Subject(Result(String, String)))
  ResolveTypedHandle(
    value: Json,
    expected: ChannelType,
    reply: Subject(Result(String, String)),
  )
  CheckLiveTreeOwner(
    address: String,
    token: tree_live.ViewToken,
    reply: Subject(Result(Nil, String)),
  )
  BindHandle(source: Json, value: Json, reply: Subject(Result(Json, String)))
  ResolveSequenceCrdt(address: String, reply: Subject(Result(Nil, String)))
  ResolveTextCrdt(address: String, reply: Subject(Result(Nil, String)))
  ResolveRoot(reply: Subject(Result(String, String)))
  ConnectionObservationRequested(
    reply: Subject(runtime_core.ConnectionObservation),
  )
  ResolveTree(
    value: Json,
    view: tree_schema.ViewSchema,
    reply: Subject(Result(String, String)),
  )
  OpenTree(value: Json, reply: Subject(Result(String, String)))
  TreeCompatibility(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reply: Subject(Result(tree_schema.Compatibility, String)),
  )
  ForkTree(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reply: Subject(Result(tree_types.CheckoutSelector, String)),
  )
  RebaseTreeOnto(
    address: String,
    source: tree_types.CheckoutSelector,
    target: tree_types.CheckoutSelector,
    reply: Subject(Result(Nil, String)),
  )
  MergeTree(
    address: String,
    target: tree_types.CheckoutSelector,
    source: tree_types.CheckoutSelector,
    dispose_source: Bool,
    reply: Subject(Result(Nil, String)),
  )
  TreeBranchStatus(
    address: String,
    selector: tree_types.CheckoutSelector,
    reply: Subject(tree_types.TreeBranchStatus),
  )
  DisposeTreeBranch(
    address: String,
    selector: tree_types.CheckoutSelector,
    reply: Subject(Result(Nil, String)),
  )
  TreeHistoryEvidence(address: String, reply: Subject(Result(Json, String)))
  PendingSummaryEvidence(reply: Subject(Result(Json, String)))
  PendingCheckpoint(reply: Subject(Result(Json, String)))
  TreeRead(
    address: String,
    selector: tree_types.CheckoutSelector,
    path: tree_types.FieldPath,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeRetainedSnapshot(
    address: String,
    reply: Subject(Result(runtime_core.TreeRetainedSnapshot, String)),
  )
  TreeMapGet(
    address: String,
    selector: tree_types.CheckoutSelector,
    path: tree_types.FieldPath,
    key: String,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeMapEntries(
    address: String,
    selector: tree_types.CheckoutSelector,
    path: tree_types.FieldPath,
    reply: Subject(Result(List(#(String, tree_types.TreeValue)), String)),
  )
  TreeArrayGet(
    address: String,
    selector: tree_types.CheckoutSelector,
    path: tree_types.FieldPath,
    index: Int,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeArrayValues(
    address: String,
    selector: tree_types.CheckoutSelector,
    path: tree_types.FieldPath,
    reply: Subject(Result(List(tree_types.TreeValue), String)),
  )
  TreeArrayGetView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    path: tree_types.FieldPath,
    index: Int,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeArrayValuesView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    path: tree_types.FieldPath,
    reply: Subject(Result(List(tree_types.TreeValue), String)),
  )
  TreeEdit(
    address: String,
    selector: tree_types.CheckoutSelector,
    edit: tree_types.Edit,
    reply: Subject(Result(Nil, String)),
  )
  TreeReadView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    path: tree_types.FieldPath,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeNodeReferenceView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    path: tree_types.FieldPath,
    reply: Subject(Result(Option(forest.NodeRef), String)),
  )
  TreeNodeReadView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reference: forest.NodeRef,
    relative_path: tree_types.FieldPath,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeNodeChildView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reference: forest.NodeRef,
    relative_path: tree_types.FieldPath,
    reply: Subject(Result(Option(forest.NodeRef), String)),
  )
  TreeNodeArrayReferencesView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reference: forest.NodeRef,
    reply: Subject(Result(List(forest.NodeRef), String)),
  )
  TreeNodeMapEntriesView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reference: forest.NodeRef,
    reply: Subject(Result(List(#(String, tree_types.TreeValue)), String)),
  )
  TreeMapGetView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    path: tree_types.FieldPath,
    key: String,
    reply: Subject(Result(Option(tree_types.TreeValue), String)),
  )
  TreeMapEntriesView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    path: tree_types.FieldPath,
    reply: Subject(Result(List(#(String, tree_types.TreeValue)), String)),
  )
  TreeEditView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    edit: tree_types.Edit,
    reply: Subject(Result(Nil, String)),
  )
  TreeNodeEditView(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reference: forest.NodeRef,
    edit: node.Edit,
    reply: Subject(Result(Nil, String)),
  )
  CreateLiveTree(
    store: Option(String),
    stored: tree_schema.StoredSchema,
    initial: Option(tree_types.TreeValue),
    view: tree_schema.ViewSchema,
    reply: Subject(Result(#(String, tree_live.ViewToken), tree_error.Error)),
  )
  OpenLiveTree(
    marker: Option(Json),
    view: tree_schema.ViewSchema,
    inspect: Bool,
    reply: Subject(Result(#(String, tree_live.ViewToken), tree_error.Error)),
  )
  LiveTreeRequest(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    request: tree_live.Request,
    reply: Subject(Result(tree_live.Response, tree_error.Error)),
  )
  FinishLiveTreeTransaction(
    core: runtime_core.Core,
    outcome: Result(tree_live.Response, tree_error.Error),
    reply: Subject(Result(tree_live.Response, tree_error.Error)),
  )
  SubscribeLiveTree(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    token: tree_live.ViewToken,
    handler: TreeSubscriptionHandler,
    reply: Subject(Result(SubscriptionToken, tree_error.Error)),
  )
  TreeTransactionBegin(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    constraints: List(tree_types.FieldPath),
    reply: Subject(Result(Nil, String)),
  )
  TreeTransactionCommit(
    address: String,
    selector: tree_types.CheckoutSelector,
    reply: Subject(Result(Nil, String)),
  )
  TreeTransactionAbort(
    address: String,
    selector: tree_types.CheckoutSelector,
    reply: Subject(Result(Nil, String)),
  )
  FinishTreeTransactionCommit(
    core: runtime_core.Core,
    send_outcome: Result(Nil, String),
    reply: Subject(Result(Nil, String)),
  )
  MonitoredProcessDown(down: process.Down)
  SubscribeTreeCommits(
    address: String,
    selector: tree_types.CheckoutSelector,
    handler: fn(TreeCommitEvent) -> Nil,
    reply: Subject(SubscriptionToken),
  )
  UnsubscribeTreeCommits(
    token: SubscriptionToken,
    reply: Subject(Result(Nil, String)),
  )
  TreeCommitSubscriberActive(
    id: Int,
    address: String,
    selector: tree_types.CheckoutSelector,
    reply: Subject(Bool),
  )
  RetainTreeRevertible(
    address: String,
    selector: tree_types.CheckoutSelector,
    revision: fluid_ids.StableId,
    kind: tree_types.TreeCommitKind,
    event_id: Int,
    reply: Subject(Result(tree_types.RevertibleId, tree_error.Error)),
  )
  RegisterTreeRevertibleDisposal(
    revertible: TreeRevertible,
    handler: fn(TreeRevertible) -> Nil,
    reply: Subject(Result(Nil, tree_error.Error)),
  )
  RegisterTreeSettlement(
    address: String,
    selector: tree_types.CheckoutSelector,
    revision: fluid_ids.StableId,
    event_id: Int,
    handler: fn(tree_types.TreeCommitOutcome) -> Nil,
    reply: Subject(Result(Nil, tree_error.Error)),
  )
  TreeRevertibleStatusRequested(
    address: String,
    selector: tree_types.CheckoutSelector,
    id: tree_types.RevertibleId,
    reply: Subject(TreeRevertibleStatus),
  )
  RevertTree(
    address: String,
    selector: tree_types.CheckoutSelector,
    id: tree_types.RevertibleId,
    dispose: Bool,
    reply: Subject(Result(Nil, String)),
  )
  DisposeTreeRevertible(
    address: String,
    selector: tree_types.CheckoutSelector,
    id: tree_types.RevertibleId,
    reply: Subject(Result(Nil, String)),
  )
  CommitDeliveryFinished(event_id: Int)
  ReplayDeferred
  FlushOutbound
  TreeUpgradeSchema(
    address: String,
    selector: tree_types.CheckoutSelector,
    view: tree_schema.ViewSchema,
    reply: Subject(Result(Nil, String)),
  )
  /// Summarize the current confirmed state to the storage of floodgate. On a
  /// success the reply carries the published Git commit ID.
  Summarize(reply: Subject(Result(String, String)))
  /// List the stored summary versions of the document, newest first.
  GetVersions(
    count: Int,
    reply: Subject(Result(List(git_storage.SummaryVersion), String)),
  )
  /// Read the snapshot that a summary version captured, by the handle of that
  /// version.
  LoadVersion(
    handle: String,
    reply: Subject(Result(summary_blob.SummaryBlob, String)),
  )
  // Reads
  GetValue(address: String, key: String, reply: Subject(Result(Json, Nil)))
  /// The optimistic value of the counter. The reply is `Error(Nil)` when the address
  /// does not exist, and when it does not name a counter channel.
  GetCounterValue(address: String, reply: Subject(Result(Int, Nil)))
  /// The optimistic value of the PN-counter. The reply is `Error(Nil)` when the
  /// address does not exist, and when it does not name a PN-counter channel.
  GetPnCounterValue(address: String, reply: Subject(Result(Int, Nil)))
  GetGCounterValue(address: String, reply: Subject(Result(Int, Nil)))
  GetMvRegisterValues(
    address: String,
    reply: Subject(Result(List(String), Nil)),
  )
  GetLwwRegisterValue(address: String, reply: Subject(Result(String, Nil)))
  GetLwwMap(address: String, key: String, reply: Subject(Result(String, Nil)))
  GetLwwMapEntries(address: String, reply: Subject(List(#(String, String))))
  GetLwwMapKeys(address: String, reply: Subject(List(String)))
  /// The accepted value of the PactMap for `key`. The reply is `Error(Nil)` when the
  /// value is pending, when the key is absent, and when the address does not
  /// name a PactMap channel.
  GetPactMapValue(
    address: String,
    key: String,
    reply: Subject(Result(Json, Nil)),
  )
  /// Every key with an accepted pact or a pending pact, in the PactMap at
  /// `address`.
  GetPactMapKeys(address: String, reply: Subject(List(String)))
  /// Whether `key` has a pending value, which a client proposed and no room
  /// has accepted yet.
  GetPactMapPending(address: String, key: String, reply: Subject(Bool))
  /// The pending proposal for `key`, which is the value with the signoff list
  /// that it waits on. The reply is `Error(Nil)` when nothing is pending, and when
  /// the address does not name a PactMap.
  GetPactMapPendingDetails(
    address: String,
    key: String,
    reply: Subject(Result(pact_map_kernel.Pending, Nil)),
  )
  /// The accepted entry for `key`, which is the value with its sequence
  /// number. The reply is `Error(Nil)` when the key has no accepted value.
  GetPactMapAccepted(
    address: String,
    key: String,
    reply: Subject(Result(pact_map_kernel.Accepted, Nil)),
  )
  /// The number of items in the queue of the FIFO work queue at `address`,
  /// which are the items that no client acquired yet. The reply is `Error(Nil)` when
  /// the address does not exist, and when it does not name an
  /// FIFO work queue channel.
  GetFifoWorkQueueSize(address: String, reply: Subject(Result(Int, Nil)))
  /// The values in the queue at `address`, which no client acquired yet, front
  /// first.
  GetFifoWorkQueueItems(address: String, reply: Subject(List(Json)))
  /// The jobs that clients hold at `address` now, keyed by acquire id and
  /// sorted by that id.
  GetFifoWorkQueueJobs(
    address: String,
    reply: Subject(List(#(String, fifo_work_queue_kernel.JobEntry))),
  )
  /// The optimistic document of the json0 channel. The reply is `Error(Nil)` when
  /// the address does not exist, and when it does not name a json0 channel.
  GetJsonOtView(address: String, reply: Subject(Result(json_ot.JsonValue, Nil)))
  /// The optimistic document of the rich-text channel. The reply is `Error(Nil)`
  /// when the address does not exist, and when it does not name a rich-text
  /// channel.
  GetRichTextOtView(
    address: String,
    reply: Subject(Result(rich_text_ot.Document, Nil)),
  )
  GetOrMapValue(
    address: String,
    key: String,
    reply: Subject(Result(OrMapValue, Nil)),
  )
  GetOrMapEntries(address: String, reply: Subject(List(#(String, OrMapValue))))
  GetOrMapKeys(address: String, reply: Subject(List(String)))
  OrSetContains(address: String, element: String, reply: Subject(Bool))
  GetOrSetValues(address: String, reply: Subject(List(String)))
  GSetContains(address: String, element: String, reply: Subject(Bool))
  GetGSetValues(address: String, reply: Subject(List(String)))
  GetSequenceValues(address: String, reply: Subject(List(Json)))
  GetSequenceLength(address: String, reply: Subject(Int))
  /// The current visible optimistic string of the text channel. The reply is
  /// `""` when the address does not exist, and when it does not name a text
  /// channel.
  GetTextValue(address: String, reply: Subject(String))
  /// The current optimistic grapheme count of the text channel. The reply is
  /// `0` when the address does not exist, and when it does not name a text
  /// channel.
  GetTextLength(address: String, reply: Subject(Int))
  GetTextSnapshot(
    address: String,
    reply: Subject(Result(text_crdt_kernel.TextCrdtSnapshot, String)),
  )
  /// The graphemes in `[start, end)` of the optimistic string of the text
  /// channel. The reply is an error string when the range `start..end` is
  /// invalid, when the address does not exist, and when the address does not
  /// name a text channel.
  GetTextSubstring(
    address: String,
    start: Int,
    end: Int,
    reply: Subject(Result(String, String)),
  )
  /// Create a stable anchor at the gap before or after the optimistic grapheme
  /// at `index`, as `bias` selects. The reply is an error string when the
  /// index is out of bounds, when the address does not exist, and when the
  /// address does not name a text channel.
  TextCrdtAnchorAt(
    address: String,
    index: Int,
    bias: text_crdt_kernel.Bias,
    reply: Subject(Result(text_crdt_kernel.TextCrdtAnchor, String)),
  )
  /// Resolve an anchor to its current optimistic grapheme index. The reply is
  /// an error string when the anchor target is stale or unknown, when the
  /// address does not exist, and when the address does not name a text
  /// channel.
  TextCrdtResolveAnchor(
    address: String,
    anchor: text_crdt_kernel.TextCrdtAnchor,
    reply: Subject(Result(Int, String)),
  )
  TwoPSetContains(address: String, element: String, reply: Subject(Bool))
  GetTwoPSetValues(address: String, reply: Subject(List(String)))
  DirectorySet(address: String, path: String, key: String, value: Json)
  DirectoryDelete(address: String, path: String, key: String)
  DirectoryClear(address: String, path: String)
  DirectoryCreateSubdirectory(address: String, path: String, name: String)
  DirectoryDeleteSubdirectory(address: String, path: String, name: String)
  CreateDirectory(reply: Subject(Result(String, String)))
  DirectoryGet(
    address: String,
    path: String,
    key: String,
    reply: Subject(Result(Json, Nil)),
  )
  DirectoryEntries(
    address: String,
    path: String,
    reply: Subject(List(#(String, Json))),
  )
  DirectorySubdirectories(
    address: String,
    path: String,
    reply: Subject(List(String)),
  )
  DirectoryHasSubdirectory(
    address: String,
    path: String,
    name: String,
    reply: Subject(Bool),
  )
  GetRegisterValue(
    address: String,
    key: String,
    policy: ReadPolicy,
    reply: Subject(Result(Json, Nil)),
  )
  GetRegisterVersions(
    address: String,
    key: String,
    reply: Subject(Result(List(Json), Nil)),
  )
  GetRegisterKeys(address: String, reply: Subject(List(String)))
  GetClaim(address: String, key: String, reply: Subject(Result(Json, Nil)))
  HasClaim(address: String, key: String, reply: Subject(Bool))
  TaskAssigned(address: String, task_id: String, reply: Subject(Bool))
  TaskQueued(address: String, task_id: String, reply: Subject(Bool))
  TaskQueues(address: String, reply: Subject(List(#(String, List(Int)))))
  GetEntries(address: String, reply: Subject(List(#(String, Json))))
  GetKeys(address: String, reply: Subject(List(String)))
  GetSize(address: String, reply: Subject(Int))
  /// Whether the server acked every local edit, which is true when the
  /// in-flight queue is empty. The confirmed state is then complete and
  /// stable.
  IsSynced(reply: Subject(Bool))
  /// The client id that the server assigned. The reply is `None` before the
  /// first handshake.
  ClientId(reply: Subject(Option(String)))
  /// Broadcast an ephemeral ripple to this document, with a `type` tag and any
  /// JSON content. The message expects no reply. There is no order, no ack,
  /// and no catch-up. The message does nothing until the handshake assigns a
  /// client id.
  SubmitRipple(ripple_type: String, content: Json)
  /// Register a subscriber that the runtime calls for every inbound ripple on
  /// the document.
  SubscribeRipple(subscriber: fn(SignalMessage(Dynamic)) -> Nil)
  /// Push a command on the presence lane, which is `joinPresence`,
  /// `updatePresence`, or `leavePresence`. Unlike a ripple, this command needs
  /// no client id. The payload carries no identity, because the server derives
  /// the key and the session from the authenticated connection.
  SubmitPresence(event: String, payload: Json)
  /// Register a subscriber that the runtime calls for every frame on the
  /// presence lane.
  SubscribePresence(subscriber: fn(PresenceFrame) -> Nil)
  // Lifecycle
  Subscribe(address: String, subscriber: fn(ChannelEvent) -> Nil)
  SubscribeCancellable(
    address: String,
    subscriber: fn(ChannelEvent) -> Nil,
    reply: Subject(Result(SubscriptionToken, String)),
  )
  SubscribeTreeEvents(
    address: String,
    selector: tree_types.CheckoutSelector,
    subscriber: fn(ChannelEvent) -> Nil,
  )
  AwaitReady(reply: Subject(Result(Nil, String)))
  /// A hook that injects a fault, for a test. It closes the live channel, so
  /// that the runtime runs its reconnect and reconcile path.
  DropChannel
  Shutdown
}

@target(erlang)
/// One ordered inbox for the presence lane. It carries the data frames and the
/// connection lifecycle events that a presence driver must react to.
///
/// The two share one channel on purpose. A driver that learned about a lost
/// session from one source, and about the diffs from another source, could
/// apply a diff that belongs to a dead session. One stream cannot represent
/// that order.
pub type PresenceFrame {
  /// A `presence_state` snapshot, encoded as `Json`. The runtime does not
  /// decode it further, because it has no decoder for the metadata of the
  /// application, and the operation lane does have one.
  PresenceState(payload: Json)
  PresenceDiff(payload: Json)
  PresenceError(payload: Json)
  /// A new document session settled. The frame carries a new client id from
  /// the server, and the features that this handshake negotiated. The runtime
  /// sends it after the first handshake and after every reconnect, and a
  /// driver rejoins on it.
  PresenceSession(client_id: String, presence_v1: Bool)
  /// The session ended. Every presence that the server held for it is gone.
  PresenceSessionLost
}

@target(erlang)
type Phase {
  Connecting(waiters: List(Subject(Result(Nil, String))))
  /// The socket is closed and the runtime is doing the handshake again. This
  /// state holds the core from before the reconnect, so its kernels, its
  /// pending entries, and its in-flight operations all stay.
  Reconnecting(core: runtime_core.Core)
  SuspendedPendingTree(core: runtime_core.Core, reason: String)
  /// The runtime is connected. `resubmit_at` is `Some(checkpoint)` while a
  /// reconnect still catches up to the point at which the runtime can
  /// resubmit the operations with no ack. It is `None` after the runtime is
  /// fully synchronized.
  Ready(core: runtime_core.Core, resubmit_at: Option(Int))
  Failed(reason: String)
}

@target(erlang)
type PendingSummary {
  PendingSummary(
    tree_id: String,
    client_id: String,
    client_sequence_number: Int,
    proposal_sequence_number: Option(Int),
    attempt_id: Int,
    reply: Option(Subject(Result(String, String))),
  )
}

@target(erlang)
type SummaryUpload {
  SummaryUpload(
    work: beam_work.Work,
    generation: Int,
    attempt_id: Int,
    reference_sequence_number: Int,
    reply: Option(Subject(Result(String, String))),
  )
}

@target(erlang)
type OrdinaryDelivery {
  OrdinaryDelivery(
    work: beam_work.Work,
    event_id: Int,
    change: Option(
      #(String, tree_types.CheckoutSelector, tree_kernel.TreeEvent),
    ),
    after_event: List(FrozenEvent),
  )
}

@target(erlang)
type FrozenEvent =
  #(
    runtime_core.ScopedTreeEvent,
    List(
      #(
        String,
        tree_types.CheckoutSelector,
        fn(ChannelEvent) -> Nil,
        Option(Int),
      ),
    ),
  )

@target(erlang)
type OrdinaryEvents {
  OrdinaryEvents(front: List(List(FrozenEvent)), back: List(List(FrozenEvent)))
}

@target(erlang)
type ActiveTreeTransaction {
  ActiveTreeTransaction(
    address: String,
    selector: tree_types.CheckoutSelector,
    caller: process.Pid,
    monitor: process.Monitor,
  )
}

@target(erlang)
type TreeCommitSubscriber {
  TreeCommitSubscriber(
    id: Int,
    address: String,
    selector: tree_types.CheckoutSelector,
    handler: TreeSubscriptionHandler,
    typed_view: Option(tree_live.ViewToken),
  )
}

@target(erlang)
@internal
pub type TreeSubscriptionHandler {
  CommitHandler(fn(TreeCommitEvent) -> Nil)
  ChangeHandler(fn(tree_kernel.TreeEvent) -> Nil)
}

@target(erlang)
type ActiveTreeCommitDelivery {
  ActiveTreeCommitDelivery(
    event_id: Int,
    address: String,
    selector: tree_types.CheckoutSelector,
    revision: Option(fluid_ids.StableId),
    acquired: Bool,
    worker: process.Pid,
    monitor: process.Monitor,
    remaining_events: List(runtime_core.ScopedTreeEvent),
  )
}

@target(erlang)
type State {
  State(
    // `host`/`port` are retained for the REST summary API (git-storage), which
    // shares floodgate's origin. The websocket path/topic/join payload now live
    // inside the transport closure.
    host: String,
    port: Int,
    connect_message: ConnectMessage,
    seed: Option(runtime_core.BootstrapSeed),
    transport: Transport,
    transport_work: Option(beam_work.Work),
    generation: Int,
    reconnect_failures: Int,
    reconnect_error: Option(String),
    channel: Option(TransportHandle),
    phase: Phase,
    recovery_waiters: Option(List(Subject(Result(Nil, String)))),
    subscribers: List(
      #(
        String,
        tree_types.CheckoutSelector,
        fn(ChannelEvent) -> Nil,
        Option(Int),
      ),
    ),
    tree_commit_subscribers: List(TreeCommitSubscriber),
    tree_commit_settlements: Dict(
      #(String, tree_types.CheckoutSelector, fluid_ids.StableId),
      List(fn(tree_types.TreeCommitOutcome) -> Nil),
    ),
    tree_revertible_disposals: List(TreeRevertibleDisposal),
    active_tree_commit_delivery: Option(ActiveTreeCommitDelivery),
    ordinary_delivery: Option(OrdinaryDelivery),
    ordinary_events: OrdinaryEvents,
    next_ordinary_event_id: Int,
    closing: Bool,
    next_tree_commit_subscription_id: Int,
    next_tree_commit_event_id: Int,
    deferred_messages: List(Msg),
    replaying_messages: List(Msg),
    ripple_subscribers: List(fn(SignalMessage(Dynamic)) -> Nil),
    /// The subscribers on the presence lane. Presence does not sequence and
    /// never touches the core, the same as a ripple.
    presence_subscribers: List(fn(PresenceFrame) -> Nil),
    /// What the handshake of the *current* connection announced. This field is
    /// on `State`, and not on the core, and that is deliberate. The core stays
    /// intact across a reconnect. A capability on the core would thus outlive
    /// the connection that negotiated it, and it could claim support on a
    /// server that does not have it.
    supported_features: Dict(String, Bool),
    writable: Bool,
    alias_waiters: Dict(
      #(String, String),
      List(Subject(Result(container.AliasResult, String))),
    ),
    claim_waiters: Dict(#(String, String), Subject(claims_kernel.ClaimOutcome)),
    /// The pending acquires on a FIFO work queue, which wait for their
    /// sequenced outcome, keyed by `#(address, acquire_id)`.
    acquire_waiters: Dict(
      #(String, String),
      Subject(fifo_work_queue_kernel.AcquireOutcome),
    ),
    /// The automatic summarization policy. The value is `None` when disabled.
    /// This field is on `State`, and not on the
    /// core, because it is part of the configuration of this client, and not
    /// part of the document.
    auto_summary: Option(summary_policy.Policy),
    /// Whether a `MaybeSummarize` wake-up is scheduled already. Without this
    /// flag, a busy document would arm a new timer for every sequenced
    /// operation.
    summary_armed: Bool,
    pending_summary: Option(PendingSummary),
    summary_upload: Option(SummaryUpload),
    next_summary_attempt_id: Int,
    active_tree_transaction: Option(ActiveTreeTransaction),
    pending_reconnect: Option(wire.ConnectionEnvelope),
    deferred_operations: List(List(wire.SequencedEnvelope)),
    /// Hold an attachment for the next actor command.
    /// A synchronous tree edit can join the same transport batch.
    pending_outbound: List(wire.OutboundOperation),
    outbound_flush_armed: Bool,
    self: Subject(Msg),
  )
}

@target(erlang)
/// Start a document runtime against a live floodgate server. The function
/// starts the actor and the channel receiver process, and it then returns the
/// subject of the actor. A caller must send `AwaitReady`, with `process.call`,
/// before it edits the document.
pub fn start(
  host host: String,
  port port: Int,
  path path: String,
  tenant tenant: String,
  document document: String,
  connect_message connect_message: ConnectMessage,
) -> Result(Subject(Msg), actor.StartError) {
  let topic = "document:" <> tenant <> ":" <> document
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport(
    host: host,
    port: port,
    connect_message: connect_message,
    transport: aquamarine_transport(host, port, path, topic, join_payload),
  )
}

@target(erlang)
/// Start a live runtime and observe each transport push before it is sent.
pub fn start_observing(
  host host: String,
  port port: Int,
  path path: String,
  tenant tenant: String,
  document document: String,
  connect_message connect_message: ConnectMessage,
  observe_push observe_push: fn(String, Json) -> Nil,
) -> Result(Subject(Msg), actor.StartError) {
  let topic = "document:" <> tenant <> ":" <> document
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport(
    host: host,
    port: port,
    connect_message: connect_message,
    transport: observing_transport(
      aquamarine_transport(host, port, path, topic, join_payload),
      observe_push,
    ),
  )
}

@target(erlang)
fn observing_transport(
  transport: Transport,
  observe_push: fn(String, Json) -> Nil,
) -> Transport {
  let Transport(connect) = transport
  Transport(connect: fn(callbacks) {
    let TransportCallbacks(on_ready, on_event, on_fail, on_close) = callbacks
    connect(TransportCallbacks(
      on_ready: fn(handle) {
        let TransportHandle(push, close, drop) = handle
        on_ready(TransportHandle(
          push: fn(event, payload) {
            observe_push(event, payload)
            push(event, payload)
          },
          close: close,
          drop: drop,
        ))
      },
      on_event: on_event,
      on_fail: on_fail,
      on_close: on_close,
    ))
  })
}

@target(erlang)
/// Start a document runtime against any transport. The live `start` function,
/// which uses aquamarine, calls this function, and so does the in-memory hub
/// test driver. `host` and `port` supply the REST summary API only. A transport
/// that serves no such API can pass any value.
pub fn start_with_transport(
  host host: String,
  port port: Int,
  connect_message connect_message: ConnectMessage,
  transport transport: Transport,
) -> Result(Subject(Msg), actor.StartError) {
  start_with_optional_seed(host, port, connect_message, transport, None, None)
}

@target(erlang)
pub fn start_with_seed(
  host host: String,
  port port: Int,
  path path: String,
  tenant tenant: String,
  document document: String,
  connect_message connect_message: ConnectMessage,
  seed seed: runtime_core.BootstrapSeed,
) -> Result(Subject(Msg), actor.StartError) {
  let topic = "document:" <> tenant <> ":" <> document
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport_and_seed(
    host: host,
    port: port,
    connect_message: connect_message,
    transport: aquamarine_transport(host, port, path, topic, join_payload),
    seed: seed,
  )
}

@target(erlang)
pub fn start_with_transport_and_seed(
  host host: String,
  port port: Int,
  connect_message connect_message: ConnectMessage,
  transport transport: Transport,
  seed seed: runtime_core.BootstrapSeed,
) -> Result(Subject(Msg), actor.StartError) {
  start_with_optional_seed(
    host,
    port,
    connect_message,
    transport,
    Some(seed),
    None,
  )
}

@target(erlang)
/// Resume a persisted checkpoint with fresh credentials.
pub fn start_with_checkpoint(
  host host: String,
  port port: Int,
  path path: String,
  tenant tenant: String,
  document document: String,
  connect_message connect_message: ConnectMessage,
  checkpoint checkpoint: Json,
) -> Result(Subject(Msg), String) {
  let topic = "document:" <> tenant <> ":" <> document
  let join_payload = case connect_message.token {
    Some(token) -> json.object([#("token", json.string(token))])
    None -> json.object([])
  }
  start_with_transport_and_checkpoint(
    host: host,
    port: port,
    connect_message: connect_message,
    transport: aquamarine_transport(host, port, path, topic, join_payload),
    checkpoint: checkpoint,
  )
}

@target(erlang)
pub fn start_with_transport_and_checkpoint(
  host host: String,
  port port: Int,
  connect_message connect_message: ConnectMessage,
  transport transport: Transport,
  checkpoint checkpoint: Json,
) -> Result(Subject(Msg), String) {
  use view_id <- result.try(
    fluid_ids.stable_id(id.uuid_v4()) |> result.map_error(string.inspect),
  )
  use core <- result.try(recovery.restore(
    checkpoint,
    tenant: connect_message.tenant_id,
    document: connect_message.document_id,
    view_id: view_id,
  ))
  start_with_optional_seed(
    host,
    port,
    connect_message,
    transport,
    None,
    Some(core),
  )
  |> result.map_error(string.inspect)
}

@target(erlang)
/// Flush queued submissions, then capture one atomic runtime state.
pub fn pending_checkpoint(runtime: Subject(Msg)) -> Result(Json, String) {
  call_runtime(runtime, PendingCheckpoint)
}

@target(erlang)
fn start_with_optional_seed(
  host: String,
  port: Int,
  connect_message: ConnectMessage,
  transport: Transport,
  seed: Option(runtime_core.BootstrapSeed),
  recovered: Option(runtime_core.Core),
) -> Result(Subject(Msg), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    let state =
      State(
        host: host,
        port: port,
        connect_message: connect_message,
        seed: seed,
        transport: transport,
        transport_work: None,
        generation: 0,
        reconnect_failures: 0,
        reconnect_error: None,
        channel: None,
        phase: case recovered {
          Some(core) -> Reconnecting(core)
          None -> Connecting([])
        },
        recovery_waiters: option.map(recovered, fn(_) { [] }),
        subscribers: [],
        tree_commit_subscribers: [],
        tree_commit_settlements: dict.new(),
        tree_revertible_disposals: [],
        active_tree_commit_delivery: None,
        ordinary_delivery: None,
        ordinary_events: OrdinaryEvents([], []),
        next_ordinary_event_id: 0,
        closing: False,
        next_tree_commit_subscription_id: 0,
        next_tree_commit_event_id: 0,
        deferred_messages: [],
        replaying_messages: [],
        ripple_subscribers: [],
        presence_subscribers: [],
        supported_features: dict.new(),
        writable: False,
        claim_waiters: dict.new(),
        alias_waiters: dict.new(),
        acquire_waiters: dict.new(),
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
        summary_upload: None,
        next_summary_attempt_id: 1,
        active_tree_transaction: None,
        pending_reconnect: None,
        deferred_operations: [],
        pending_outbound: [],
        outbound_flush_armed: False,
        self: self,
      )
    let _ = process.send_after(self, heartbeat_interval_milliseconds, Heartbeat)
    let work = connect_transport(transport, self, 0)
    let state = State(..state, transport_work: Some(work))
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(MonitoredProcessDown)
    Ok(
      actor.initialised(state)
      |> actor.selecting(selector)
      |> actor.returning(self),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

@target(erlang)
/// Wait until the handshake completes or fails.
pub fn await_ready(runtime: Subject(Msg)) -> Result(Nil, String) {
  call_runtime(runtime, AwaitReady)
}

@target(erlang)
pub fn connection_observation(
  runtime: Subject(Msg),
) -> runtime_core.ConnectionObservation {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: ConnectionObservationRequested,
  )
}

@target(erlang)
pub fn resolve_root(runtime: Subject(Msg)) -> Result(String, String) {
  call_runtime(runtime, ResolveRoot)
}

@target(erlang)
pub fn resolve_typed_handle(
  runtime: Subject(Msg),
  value: Json,
  expected: ChannelType,
) -> Result(String, String) {
  call_runtime(runtime, fn(reply) { ResolveTypedHandle(value, expected, reply) })
}

@target(erlang)
@internal
pub fn require_live_tree_owner(
  runtime: Subject(Msg),
  tree: tree_api.Tree(a),
) -> Result(Nil, String) {
  call_runtime(runtime, fn(reply) {
    CheckLiveTreeOwner(
      tree_api.channel_address(tree),
      tree_api.owner_token(tree),
      reply,
    )
  })
}

@target(erlang)
pub fn resolve_tree(
  runtime: Subject(Msg),
  value: Json,
  view: tree_schema.ViewSchema,
) -> Result(String, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { ResolveTree(value, view, reply) },
  )
}

@target(erlang)
pub fn open_tree(runtime: Subject(Msg), value: Json) -> Result(String, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { OpenTree(value, reply) },
  )
}

@target(erlang)
pub fn tree_compatibility(
  runtime: Subject(Msg),
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(tree_schema.Compatibility, String) {
  tree_compatibility_on(runtime, address, tree_types.DocumentCheckout, view)
}

@target(erlang)
pub fn tree_compatibility_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(tree_schema.Compatibility, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TreeCompatibility(address, selector, view, reply) },
  )
}

@target(erlang)
pub fn tree_fork(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(tree_types.CheckoutSelector, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { ForkTree(address, selector, view, reply) },
  )
}

@target(erlang)
pub fn tree_rebase_onto(
  runtime: Subject(Msg),
  address: String,
  source: tree_types.CheckoutSelector,
  target: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { RebaseTreeOnto(address, source, target, reply) },
  )
}

@target(erlang)
pub fn tree_merge(
  runtime: Subject(Msg),
  address: String,
  target: tree_types.CheckoutSelector,
  source: tree_types.CheckoutSelector,
  dispose_source: Bool,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      MergeTree(address, target, source, dispose_source, reply)
    },
  )
}

@target(erlang)
pub fn tree_branch_status(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
) -> tree_types.TreeBranchStatus {
  case process.subject_owner(runtime) {
    Ok(owner) ->
      case process.is_alive(owner) {
        True ->
          process.call(
            runtime,
            waiting: connect_timeout_milliseconds,
            sending: fn(reply) { TreeBranchStatus(address, selector, reply) },
          )
        False -> tree_types.BranchDisposed
      }
    Error(_) -> tree_types.BranchDisposed
  }
}

@target(erlang)
pub fn tree_dispose_branch(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { DisposeTreeBranch(address, selector, reply) },
  )
}

@target(erlang)
pub fn tree_history_evidence(
  runtime: Subject(Msg),
  address: String,
) -> Result(Json, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TreeHistoryEvidence(address, reply) },
  )
}

@target(erlang)
@internal
pub fn pending_summary_evidence(runtime: Subject(Msg)) -> Result(Json, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { PendingSummaryEvidence(reply) },
  )
}

@target(erlang)
/// Read a tree in the checked document core. This is not a typed tree facade.
pub fn tree_read(
  runtime: Subject(Msg),
  address: String,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeRead(address, tree_types.DocumentCheckout, path, reply)
    },
  )
}

@target(erlang)
pub fn tree_retained_snapshot(
  runtime: Subject(Msg),
  address: String,
) -> Result(runtime_core.TreeRetainedSnapshot, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TreeRetainedSnapshot(address, reply) },
  )
}

@target(erlang)
pub fn tree_read_view(
  runtime: Subject(Msg),
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  tree_read_view_on(runtime, address, tree_types.DocumentCheckout, view, path)
}

@target(erlang)
pub fn tree_read_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  call_runtime(runtime, fn(reply) {
    TreeReadView(address, selector, view, path, reply)
  })
}

@target(erlang)
pub fn tree_node_reference_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(forest.NodeRef), String) {
  call_runtime(runtime, fn(reply) {
    TreeNodeReferenceView(address, selector, view, path, reply)
  })
}

@target(erlang)
pub fn tree_node_read_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  relative_path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), String) {
  call_runtime(runtime, fn(reply) {
    TreeNodeReadView(address, selector, view, reference, relative_path, reply)
  })
}

@target(erlang)
pub fn tree_node_child_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  relative_path: tree_types.FieldPath,
) -> Result(Option(forest.NodeRef), String) {
  call_runtime(runtime, fn(reply) {
    TreeNodeChildView(address, selector, view, reference, relative_path, reply)
  })
}

@target(erlang)
pub fn tree_node_array_references_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
) -> Result(List(forest.NodeRef), String) {
  call_runtime(runtime, fn(reply) {
    TreeNodeArrayReferencesView(address, selector, view, reference, reply)
  })
}

@target(erlang)
pub fn tree_node_map_entries_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  call_runtime(runtime, fn(reply) {
    TreeNodeMapEntriesView(address, selector, view, reference, reply)
  })
}

@target(erlang)
pub fn tree_map_get(
  runtime: Subject(Msg),
  address: String,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeMapGet(address, tree_types.DocumentCheckout, path, key, reply)
    },
  )
}

@target(erlang)
pub fn tree_map_get_view(
  runtime: Subject(Msg),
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

@target(erlang)
pub fn tree_map_get_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeMapGetView(address, selector, view, path, key, reply)
    },
  )
}

@target(erlang)
pub fn tree_map_entries(
  runtime: Subject(Msg),
  address: String,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeMapEntries(address, tree_types.DocumentCheckout, path, reply)
    },
  )
}

@target(erlang)
pub fn tree_array_get(
  runtime: Subject(Msg),
  address: String,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeArrayGet(address, tree_types.DocumentCheckout, path, index, reply)
    },
  )
}

@target(erlang)
pub fn tree_array_get_view(
  runtime: Subject(Msg),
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

@target(erlang)
pub fn tree_array_get_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeArrayGetView(address, selector, view, path, index, reply)
    },
  )
}

@target(erlang)
pub fn tree_array_values(
  runtime: Subject(Msg),
  address: String,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeArrayValues(address, tree_types.DocumentCheckout, path, reply)
    },
  )
}

@target(erlang)
pub fn tree_array_values_view(
  runtime: Subject(Msg),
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

@target(erlang)
pub fn tree_array_values_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeArrayValuesView(address, selector, view, path, reply)
    },
  )
}

@target(erlang)
pub fn tree_map_entries_view(
  runtime: Subject(Msg),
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

@target(erlang)
pub fn tree_map_entries_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeMapEntriesView(address, selector, view, path, reply)
    },
  )
}

@target(erlang)
/// Submit one tree edit through the document transport.
pub fn tree_edit(
  runtime: Subject(Msg),
  address: String,
  edit: tree_types.Edit,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeEdit(address, tree_types.DocumentCheckout, edit, reply)
    },
  )
}

@target(erlang)
pub fn tree_edit_view(
  runtime: Subject(Msg),
  address: String,
  view: tree_schema.ViewSchema,
  edit: tree_types.Edit,
) -> Result(Nil, String) {
  tree_edit_view_on(runtime, address, tree_types.DocumentCheckout, view, edit)
}

@target(erlang)
pub fn tree_edit_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  edit: tree_types.Edit,
) -> Result(Nil, String) {
  call_runtime(runtime, fn(reply) {
    TreeEditView(address, selector, view, edit, reply)
  })
}

@target(erlang)
pub fn tree_node_edit_view_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  edit: node.Edit,
) -> Result(Nil, String) {
  call_runtime(runtime, fn(reply) {
    TreeNodeEditView(address, selector, view, reference, edit, reply)
  })
}

@target(erlang)
@internal
pub fn create_live_tree(
  runtime: Subject(Msg),
  store: Option(String),
  compiled: tree_builder.Compiled(a),
  initial: a,
) -> Result(tree_api.Tree(a), tree_error.Error) {
  use root <- result.try(
    tree_builder.encode_new(compiled, initial)
    |> result.map_error(tree_error.InvalidValue),
  )
  use #(address, token) <- result.try(call_runtime_with_errors(
    runtime,
    fn(reply) {
      CreateLiveTree(
        store,
        tree_builder.stored(compiled),
        root,
        tree_builder.view(compiled),
        reply,
      )
    },
    tree_error.ClosedRuntime,
    tree_error.RequestTimeout,
  ))
  Ok(bound_tree(runtime, address, compiled, token))
}

@target(erlang)
@internal
pub fn open_live_tree(
  runtime: Subject(Msg),
  marker: Option(Json),
  compiled: tree_builder.Compiled(a),
  inspect: Bool,
) -> Result(tree_api.Tree(a), tree_error.Error) {
  use #(address, token) <- result.try(call_runtime_with_errors(
    runtime,
    fn(reply) {
      OpenLiveTree(marker, tree_builder.view(compiled), inspect, reply)
    },
    tree_error.ClosedRuntime,
    tree_error.RequestTimeout,
  ))
  Ok(bound_tree(runtime, address, compiled, token))
}

@target(erlang)
@internal
pub fn bound_tree(
  runtime: Subject(Msg),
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

@target(erlang)
fn tree_backend(
  connection: Subject(Msg),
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

@target(erlang)
pub fn live_request(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  request: tree_live.Request,
) -> Result(tree_live.Response, tree_error.Error) {
  call_runtime_with_errors(
    runtime,
    fn(reply) { LiveTreeRequest(address, selector, view, request, reply) },
    tree_error.ClosedRuntime,
    tree_error.RequestTimeout,
  )
}

@target(erlang)
@internal
pub fn subscribe_live_commits(
  runtime: Subject(Msg),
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

@target(erlang)
@internal
pub fn subscribe_live_changes(
  runtime: Subject(Msg),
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

@target(erlang)
fn subscribe_live_tree(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  token: tree_live.ViewToken,
  handler: TreeSubscriptionHandler,
) -> Result(fn() -> Nil, tree_error.Error) {
  use subscription <- result.try(call_runtime_with_errors(
    runtime,
    fn(reply) {
      SubscribeLiveTree(address, selector, view, token, handler, reply)
    },
    tree_error.ClosedRuntime,
    tree_error.RequestTimeout,
  ))
  Ok(fn() { unsubscribe(subscription) })
}

@target(erlang)
pub fn begin_tree_transaction(
  runtime: Subject(Msg),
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

@target(erlang)
pub fn begin_tree_transaction_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  constraints: List(tree_types.FieldPath),
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeTransactionBegin(address, selector, view, constraints, reply)
    },
  )
}

@target(erlang)
pub fn commit_tree_transaction(
  runtime: Subject(Msg),
  address: String,
) -> Result(Nil, String) {
  commit_tree_transaction_on(runtime, address, tree_types.DocumentCheckout)
}

@target(erlang)
pub fn commit_tree_transaction_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TreeTransactionCommit(address, selector, reply) },
  )
}

@target(erlang)
pub fn abort_tree_transaction(
  runtime: Subject(Msg),
  address: String,
) -> Result(Nil, String) {
  abort_tree_transaction_on(runtime, address, tree_types.DocumentCheckout)
}

@target(erlang)
pub fn abort_tree_transaction_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TreeTransactionAbort(address, selector, reply) },
  )
}

@target(erlang)
pub fn subscribe_tree_commits(
  runtime: Subject(Msg),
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

@target(erlang)
pub fn subscribe_tree_commits_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  handler: fn(TreeCommitEvent) -> Nil,
) -> SubscriptionToken {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      SubscribeTreeCommits(address, selector, handler, reply)
    },
  )
}

@target(erlang)
@internal
pub fn tree_commit_subscription_active(
  token: SubscriptionToken,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Bool {
  process.call(
    token.runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      TreeCommitSubscriberActive(token.id, address, selector, reply)
    },
  )
}

@target(erlang)
pub fn subscribe_tree_events_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  handler: fn(ChannelEvent) -> Nil,
) -> Nil {
  process.send(runtime, SubscribeTreeEvents(address, selector, handler))
}

@target(erlang)
pub fn subscribe_cancellable(
  runtime: Subject(Msg),
  address: String,
  handler: fn(ChannelEvent) -> Nil,
) -> Result(SubscriptionToken, String) {
  call_runtime(runtime, fn(reply) {
    SubscribeCancellable(address, handler, reply)
  })
}

@target(erlang)
pub fn unsubscribe(token: SubscriptionToken) -> Nil {
  let _ =
    call_runtime(token.runtime, fn(reply) {
      UnsubscribeTreeCommits(token, reply)
    })
  Nil
}

@target(erlang)
/// Return the stable revision without an actor request.
pub fn tree_revertible_revision(
  revertible: TreeRevertible,
) -> fluid_ids.StableId {
  revertible.revision
}

@target(erlang)
@internal
pub fn tree_revertible_id(
  revertible: TreeRevertible,
) -> tree_types.RevertibleId {
  revertible.id
}

@target(erlang)
pub fn tree_revertible_status(
  revertible: TreeRevertible,
) -> TreeRevertibleStatus {
  case process.subject_owner(revertible.runtime) {
    Error(_) -> RevertibleDisposed
    Ok(owner) -> {
      let monitor = process.monitor(owner)
      let reply = process.new_subject()
      let selector =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) { RevertibleDisposed })
      process.send(
        revertible.runtime,
        TreeRevertibleStatusRequested(
          revertible.address,
          revertible.selector,
          revertible.id,
          reply,
        ),
      )
      let status = case
        process.selector_receive(selector, connect_timeout_milliseconds)
      {
        Ok(status) -> status
        Error(_) -> RevertibleDisposed
      }
      process.demonitor_process(monitor)
      status
    }
  }
}

@target(erlang)
pub fn tree_dispose_revertible(
  revertible: TreeRevertible,
) -> Result(Nil, String) {
  case process.subject_owner(revertible.runtime) {
    Ok(owner) ->
      case process.is_alive(owner) {
        True ->
          process.call(
            revertible.runtime,
            waiting: connect_timeout_milliseconds,
            sending: fn(reply) {
              DisposeTreeRevertible(
                revertible.address,
                revertible.selector,
                revertible.id,
                reply,
              )
            },
          )
        False -> Error("tree revertible is disposed")
      }
    Error(_) -> Error("tree revertible is disposed")
  }
}

@target(erlang)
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
  use _ <- result.try(call_runtime_with_errors(
    revertible.runtime,
    fn(reply) { RegisterTreeRevertibleDisposal(revertible, on_disposed, reply) },
    tree_error.ClosedRuntime,
    tree_error.RequestTimeout,
  ))
  Ok(revertible)
}

@target(erlang)
pub fn tree_revert(
  revertible: TreeRevertible,
  dispose: Bool,
) -> Result(Nil, String) {
  case process.subject_owner(revertible.runtime) {
    Ok(owner) ->
      case process.is_alive(owner) {
        True ->
          process.call(
            revertible.runtime,
            waiting: connect_timeout_milliseconds,
            sending: fn(reply) {
              RevertTree(
                revertible.address,
                revertible.selector,
                revertible.id,
                dispose,
                reply,
              )
            },
          )
        False -> Error("tree revertible is disposed")
      }
    Error(_) -> Error("tree revertible is disposed")
  }
}

@target(erlang)
pub fn tree_upgrade_schema(
  runtime: Subject(Msg),
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(Nil, String) {
  tree_upgrade_schema_on(runtime, address, tree_types.DocumentCheckout, view)
}

@target(erlang)
pub fn tree_upgrade_schema_on(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TreeUpgradeSchema(address, selector, view, reply) },
  )
}

@target(erlang)
pub fn resolve_sequence_crdt(
  runtime: Subject(Msg),
  address: String,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { ResolveSequenceCrdt(address, reply) },
  )
}

@target(erlang)
pub fn resolve_text_crdt(
  runtime: Subject(Msg),
  address: String,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { ResolveTextCrdt(address, reply) },
  )
}

@target(erlang)
/// An anchor at the start of the text. It always resolves to `0`. The function
/// is pure. It needs no message to the actor, because the anchor carries no
/// document state.
pub fn text_crdt_start_anchor() -> text_crdt_kernel.TextCrdtAnchor {
  runtime_core.text_crdt_start_anchor()
}

@target(erlang)
/// An anchor at the end of the text. It always resolves to the current grapheme
/// count, and it moves as the text becomes longer. The function is pure, the
/// same as `text_crdt_start_anchor`.
pub fn text_crdt_end_anchor() -> text_crdt_kernel.TextCrdtAnchor {
  runtime_core.text_crdt_end_anchor()
}

@target(erlang)
/// Encode an anchor as a self-describing JSON value, for example to send it
/// through presence for a shared cursor. The function is pure.
pub fn text_crdt_anchor_to_json(
  anchor: text_crdt_kernel.TextCrdtAnchor,
) -> Json {
  runtime_core.text_crdt_anchor_to_json(anchor)
}

@target(erlang)
/// Decode an anchor from a JSON string that `text_crdt_anchor_to_json` produced. The
/// result is an error string for malformed JSON. The function is pure.
pub fn text_crdt_anchor_from_json(
  json_string: String,
) -> Result(text_crdt_kernel.TextCrdtAnchor, String) {
  runtime_core.text_crdt_anchor_from_json(json_string)
}

@target(erlang)
/// Summarize the current confirmed state to the storage of floodgate. On a
/// success the function returns the published Git commit ID from `summaryAck`.
/// The connection must be fully synchronized, and the token must carry the
/// `summary:write` scope.
pub fn summarize(runtime: Subject(Msg)) -> Result(String, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: Summarize,
  )
}

@target(erlang)
/// Install the automatic summarization policy. A value of `None` clears it.
pub fn auto_summarize(
  runtime: Subject(Msg),
  policy: Option(summary_policy.Policy),
) -> Nil {
  process.send(runtime, SetAutoSummary(policy))
}

@target(erlang)
/// How far the document moved past the newest checkpoint that this client knows
/// about. The result is zero before the first handshake.
pub fn operations_since_summary(runtime: Subject(Msg)) -> Int {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: OperationsSinceSummary,
  )
}

@target(erlang)
/// Whether the client is caught up, which is true when the server acked every
/// local edit. The confirmed state is then complete and stable.
pub fn is_synced(runtime: Subject(Msg)) -> Bool {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: IsSynced,
  )
}

@target(erlang)
/// The client id that the server assigned to this connection. The result is
/// `None` before the first handshake completes.
///
/// A reconnect does not keep the value. There is always *a* current id, and
/// `adopt_reconnect` replaces it with the id that the new handshake assigns.
/// That id can differ from the previous one. A caller that holds the id across
/// a disconnect must read it again. It must not use a cached value.
pub fn client_id(runtime: Subject(Msg)) -> Option(String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: ClientId,
  )
}

@target(erlang)
fn client_id_of(state: State) -> Option(String) {
  case state.phase {
    Ready(core, _) -> Some(core.client_id)
    Reconnecting(core) | SuspendedPendingTree(core, _) -> Some(core.client_id)
    Connecting(_) | Failed(_) -> None
  }
}

@target(erlang)
pub fn claim_once(
  runtime: Subject(Msg),
  address: String,
  key: String,
  value: Json,
) -> ClaimSubmitReply {
  let outcome = process.new_subject()
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { ClaimOnce(address, key, value, outcome, reply) },
  )
}

@target(erlang)
pub fn compare_and_set_claim(
  runtime: Subject(Msg),
  address: String,
  key: String,
  value: Json,
) -> ClaimSubmitReply {
  let outcome = process.new_subject()
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) {
      CompareAndSetClaim(address, key, value, outcome, reply)
    },
  )
}

@target(erlang)
pub fn get_claim(
  runtime: Subject(Msg),
  address: String,
  key: String,
) -> Result(Json, Nil) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { GetClaim(address, key, reply) },
  )
}

@target(erlang)
pub fn has_claim(runtime: Subject(Msg), address: String, key: String) -> Bool {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { HasClaim(address, key, reply) },
  )
}

@target(erlang)
pub fn task_manager_volunteer(
  runtime: Subject(Msg),
  address: String,
  task_id: String,
) -> task_manager_kernel.VolunteerOutcome {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { VolunteerTask(address, task_id, reply) },
  )
}

@target(erlang)
pub fn task_manager_abandon(
  runtime: Subject(Msg),
  address: String,
  task_id: String,
) -> Nil {
  process.send(runtime, AbandonTask(address, task_id))
}

@target(erlang)
pub fn task_manager_complete(
  runtime: Subject(Msg),
  address: String,
  task_id: String,
) -> Result(Nil, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { CompleteTask(address, task_id, reply) },
  )
}

@target(erlang)
pub fn task_manager_assigned(
  runtime: Subject(Msg),
  address: String,
  task_id: String,
) -> Bool {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TaskAssigned(address, task_id, reply) },
  )
}

@target(erlang)
pub fn task_manager_queued(
  runtime: Subject(Msg),
  address: String,
  task_id: String,
) -> Bool {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TaskQueued(address, task_id, reply) },
  )
}

@target(erlang)
pub fn task_manager_queues(
  runtime: Subject(Msg),
  address: String,
) -> List(#(String, List(Int))) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { TaskQueues(address, reply) },
  )
}

@target(erlang)
/// List the stored summary versions of the document, newest first. This is the
/// client half of the `getVersions` function of Fluid. The token must carry the
/// `doc:read` scope.
pub fn get_versions(
  runtime: Subject(Msg),
  count: Int,
) -> Result(List(git_storage.SummaryVersion), String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { GetVersions(count, reply) },
  )
}

@target(erlang)
/// Read the snapshot that a published summary commit captured.
/// `get_versions` and the return value of `summarize` both give the commit ID.
/// The function does not change the live document. It reads the stored
/// blob at one point in time.
pub fn load_version(
  runtime: Subject(Msg),
  handle: String,
) -> Result(summary_blob.SummaryBlob, String) {
  process.call(
    runtime,
    waiting: connect_timeout_milliseconds,
    sending: fn(reply) { LoadVersion(handle, reply) },
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Receiver process / transport wiring
// ─────────────────────────────────────────────────────────────────────────────

@target(erlang)
/// Ask the transport to connect, and route its lifecycle callbacks into actor
/// messages. The runtime calls this function at startup and at every
/// reconnect.
fn connect_transport(
  transport: Transport,
  runtime: Subject(Msg),
  generation: Int,
) -> beam_work.Work {
  beam_work.start(process.self(), fn() {
    transport.connect(
      TransportCallbacks(
        on_ready: fn(handle) {
          process.send(runtime, ChannelReady(generation, handle))
        },
        on_event: fn(event, payload) {
          process.send(runtime, Inbound(generation, event, payload))
        },
        on_fail: fn(reason) {
          process.send(runtime, ChannelFailed(generation, reason))
        },
        on_close: fn(reason) {
          process.send(runtime, ChannelClosed(generation, reason))
        },
      ),
    )
  })
}

@target(erlang)
/// The default transport: a dedicated receiver process that owns one aquamarine
/// channel. `connect` joins the channel, and it blocks in its own process while
/// it does that. It then announces the handle, and it forwards the inbound
/// frames until the channel closes.
fn aquamarine_transport(
  host: String,
  port: Int,
  path: String,
  topic: String,
  join_payload: Json,
) -> Transport {
  Transport(connect: fn(callbacks: TransportCallbacks) -> Nil {
    case
      gun_connection.open(
        gun_connection.options()
          |> gun_connection.with_protocols([gun_connection.Http1]),
        host,
        port,
      )
    {
      Error(error) -> callbacks.on_fail(string.inspect(error))
      Ok(connection) -> {
        use <- beam_work.with_cleanup(fn() {
          let _ = gun_connection.close(connection)
          Nil
        })
        let joined = {
          let timeout = gun_connection.Milliseconds(5000)
          use protocol <- result.try(gun_connection.await_up(
            connection,
            timeout,
          ))
          use stream <- result.try(websocket.upgrade_with_protocol_and_options(
            connection,
            protocol,
            path,
            [],
            websocket.upgrade_options()
              |> websocket.with_closing_timeout(gun_connection.Milliseconds(1)),
          ))
          use _ <- result.try(websocket.await_upgrade(
            connection,
            stream,
            timeout,
          ))
          let socket = websocket.socket(connection, stream, timeout)
          let transport =
            aquamarine_tx.Transport(
              send_text: fn(text) {
                websocket.send_text(socket, text)
                |> result.map_error(aquamarine_tx.from_gluegun)
              },
              receive: fn() {
                case websocket.receive_app_frame(socket) {
                  Ok(gun_message.Text(text)) -> Ok(aquamarine_tx.Text(text))
                  Ok(gun_message.Binary(bytes)) ->
                    Ok(aquamarine_tx.Binary(bytes))
                  Ok(_) -> Ok(aquamarine_tx.Closed)
                  Error(error) -> Error(aquamarine_tx.from_gluegun(error))
                }
              },
              close: fn() {
                gun_connection.close(connection)
                |> result.map_error(aquamarine_tx.from_gluegun)
              },
            )
          Ok(aquamarine_channel.connect_with(
            fn() { Ok(transport) },
            topic,
            join_payload,
            phoenix.codec(),
            30_000,
          ))
        }
        case joined {
          Error(error) -> callbacks.on_fail(string.inspect(error))
          Ok(Error(error)) -> callbacks.on_fail(string.inspect(error))
          Ok(Ok(channel)) -> {
            use <- beam_work.with_cleanup(fn() {
              let _ = aquamarine.close(channel)
              Nil
            })
            callbacks.on_ready(aquamarine_handle(channel))
            aquamarine_receive_loop(channel, callbacks)
          }
        }
      }
    }
  })
}

@target(erlang)
fn aquamarine_handle(channel: Channel) -> TransportHandle {
  let teardown = fn() {
    let _ = aquamarine.close(channel)
    Nil
  }
  TransportHandle(
    push: fn(event, payload) { aquamarine_push(channel, event, payload) },
    // A live aquamarine channel has no distinct "drop" — closing it triggers
    // the same receiver error that drives reconnect.
    close: teardown,
    drop: teardown,
  )
}

@target(erlang)
fn aquamarine_receive_loop(
  channel: Channel,
  callbacks: TransportCallbacks,
) -> Nil {
  case aquamarine.receive(channel) {
    Ok(incoming) -> {
      // aquamarine hands back its own `Dynamic` term from decoding the wire
      // text. Convert it to `Json` here, at the one place the foreign value
      // enters this module, so `TransportCallbacks` never carries a `Dynamic`.
      callbacks.on_event(incoming.event, wire.dynamic_to_json(incoming.payload))
      aquamarine_receive_loop(channel, callbacks)
    }
    Error(error) -> callbacks.on_close(string.inspect(error))
  }
}

@target(erlang)
fn aquamarine_push(
  channel: Channel,
  event: String,
  payload: Json,
) -> Result(Nil, String) {
  case aquamarine.push(channel, event, payload) {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> Error("channel push failed: " <> string.inspect(error))
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Actor
// ─────────────────────────────────────────────────────────────────────────────

@target(erlang)
fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    OrdinaryScopeActive(generation, address, selector, subscription, reply) -> {
      let live =
        !state.closing
        && generation == state.generation
        && case subscription {
          None -> True
          Some(id) ->
            list.any(state.subscribers, fn(subscriber) {
              subscriber.0 == address
              && subscriber.1 == selector
              && subscriber.3 == Some(id)
            })
        }
        && case selector {
          tree_types.DocumentCheckout -> True
          _ ->
            case phase_core(state.phase) {
              Some(core) ->
                runtime_core.tree_branch_status(core, address, selector)
                != runtime_core.BranchDisposed
              None -> False
            }
        }
      process.send(reply, live)
      actor.continue(state)
    }
    _ ->
      case state.closing {
        True -> handle_closing(state, msg)
        False -> handle_open(state, msg)
      }
  }
}

@target(erlang)
fn handle_closing(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case state.active_tree_commit_delivery {
    Some(active) ->
      case msg {
        Shutdown -> actor.continue(state)
        CommitDeliveryFinished(event_id) if event_id == active.event_id ->
          handle_message(state, msg)
        MonitoredProcessDown(process.ProcessDown(monitor, _, _))
          if monitor == active.monitor
        -> handle_message(state, msg)
        TreeBranchStatus(_, _, reply) -> {
          process.send(reply, tree_types.BranchDisposed)
          actor.continue(state)
        }
        TreeCommitSubscriberActive(_, _, _, reply) -> {
          process.send(reply, False)
          actor.continue(state)
        }
        SubscribeTreeCommits(_, _, _, reply) -> {
          process.send(
            reply,
            SubscriptionToken(
              state.self,
              state.next_tree_commit_subscription_id,
            ),
          )
          actor.continue(state)
        }
        RetainTreeRevertible(_, _, _, _, _, _)
        | RegisterTreeRevertibleDisposal(_, _, _)
        | RegisterTreeSettlement(_, _, _, _, _, _)
        | UnsubscribeTreeCommits(_, _) -> reject_closing_message(state, msg)
        TreeRevertibleStatusRequested(_, _, _, reply) -> {
          process.send(reply, RevertibleDisposed)
          actor.continue(state)
        }
        SubscribeTreeEvents(_, _, _) -> actor.continue(state)
        _ -> reject_closing_message(state, msg)
      }
    None ->
      case state.replaying_messages {
        [] -> reject_closing_message(state, msg)
        [next, ..rest] -> {
          process.send(state.self, ReplayDeferred)
          let rest = case msg {
            ReplayDeferred -> rest
            _ -> list.append(rest, [msg])
          }
          reject_closing_message(State(..state, replaying_messages: rest), next)
        }
      }
  }
}

@target(erlang)
fn reject_closing_message(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    SubscribeCancellable(_, _, reply) -> {
      process.send(reply, Error("document runtime is closed"))
      actor.continue(state)
    }
    CreateLiveTree(_, _, _, _, reply) | OpenLiveTree(_, _, _, reply) -> {
      process.send(reply, Error(tree_error.ClosedRuntime))
      actor.continue(state)
    }
    LiveTreeRequest(_, _, _, _, reply)
    | FinishLiveTreeTransaction(_, _, reply) -> {
      process.send(reply, Error(tree_error.ClosedRuntime))
      actor.continue(state)
    }
    SubscribeLiveTree(_, _, _, _, _, reply) -> {
      process.send(reply, Error(tree_error.ClosedRuntime))
      actor.continue(state)
    }
    Shutdown -> handle_message(state, msg)
    ReplayDeferred -> actor.continue(state)
    TreeBranchStatus(_, _, reply) -> {
      process.send(reply, tree_types.BranchDisposed)
      actor.continue(state)
    }
    TreeCommitSubscriberActive(_, _, _, reply) -> {
      process.send(reply, False)
      actor.continue(state)
    }
    SubscribeTreeCommits(_, _, _, reply) -> {
      process.send(
        reply,
        SubscriptionToken(state.self, state.next_tree_commit_subscription_id),
      )
      actor.continue(state)
    }
    UnsubscribeTreeCommits(_, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(state)
    }
    TreeRevertibleStatusRequested(_, _, _, reply) -> {
      process.send(reply, RevertibleDisposed)
      actor.continue(state)
    }
    SubscribeTreeEvents(_, _, _) -> actor.continue(state)
    ConnectionObservationRequested(_)
    | OperationsSinceSummary(_)
    | IsSynced(_)
    | ClientId(_)
    | GetValue(_, _, _)
    | GetCounterValue(_, _)
    | GetPnCounterValue(_, _)
    | GetGCounterValue(_, _)
    | GetMvRegisterValues(_, _)
    | GetLwwRegisterValue(_, _)
    | GetLwwMap(_, _, _)
    | GetLwwMapEntries(_, _)
    | GetLwwMapKeys(_, _)
    | GetPactMapValue(_, _, _)
    | GetPactMapKeys(_, _)
    | GetPactMapPending(_, _, _)
    | GetPactMapPendingDetails(_, _, _)
    | GetPactMapAccepted(_, _, _)
    | GetFifoWorkQueueSize(_, _)
    | GetFifoWorkQueueItems(_, _)
    | GetFifoWorkQueueJobs(_, _)
    | GetJsonOtView(_, _)
    | GetRichTextOtView(_, _)
    | GetOrMapValue(_, _, _)
    | GetOrMapEntries(_, _)
    | GetOrMapKeys(_, _)
    | OrSetContains(_, _, _)
    | GetOrSetValues(_, _)
    | GSetContains(_, _, _)
    | GetGSetValues(_, _)
    | GetSequenceValues(_, _)
    | GetSequenceLength(_, _)
    | GetTextValue(_, _)
    | GetTextLength(_, _)
    | GetTextSnapshot(_, _)
    | GetTextSubstring(_, _, _, _)
    | TextCrdtResolveAnchor(_, _, _)
    | TwoPSetContains(_, _, _)
    | GetTwoPSetValues(_, _)
    | DirectoryGet(_, _, _, _)
    | DirectoryEntries(_, _, _)
    | DirectorySubdirectories(_, _, _)
    | DirectoryHasSubdirectory(_, _, _, _)
    | GetRegisterValue(_, _, _, _)
    | GetRegisterVersions(_, _, _)
    | GetRegisterKeys(_, _)
    | GetEntries(_, _)
    | GetKeys(_, _)
    | GetSize(_, _) -> handle_message(state, msg)
    AwaitReady(reply)
    | ResolveAddress(_, reply)
    | CheckLiveTreeOwner(_, _, reply)
    | ResolveSequenceCrdt(_, reply)
    | ResolveTextCrdt(_, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    ResolveRoot(reply)
    | ResolveTree(_, _, reply)
    | OpenTree(_, reply)
    | ResolveHandleAddress(_, reply)
    | ResolveTypedHandle(_, _, reply)
    | Summarize(reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    BindHandle(_, _, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    CreateMap(reply)
    | CreateCounter(reply)
    | CreatePnCounter(reply)
    | CreateGCounter(reply)
    | CreateMvRegister(reply)
    | CreateLwwRegister(reply)
    | CreateLwwMap(reply)
    | CreatePactMap(reply)
    | CreateFifoWorkQueue(reply)
    | CreateSequenceCrdt(reply)
    | CreateTextCrdt(reply)
    | CreateOrMap(_, reply)
    | CreateOrSet(reply)
    | CreateGSet(reply)
    | CreateTwoPSet(reply)
    | CreateRegisterMap(reply)
    | CreateClaims(reply)
    | CreateJsonOt(reply)
    | CreateRichTextOt(reply)
    | CreateTaskManager(reply)
    | CreateDirectory(reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    CreateDataStore(reply)
    | DataStoreRoot(_, reply)
    | CreateMapIn(_, reply)
    | CreateTree(_, _, _, reply)
    | CreateTreeIn(_, _, _, _, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    TrySetAlias(_, _, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    IncrementGCounter(_, _, reply)
    | SetLwwRegister(_, _, reply)
    | SetLwwMap(_, _, _, reply)
    | RemoveLwwMap(_, _, reply)
    | InsertSequenceItem(_, _, _, reply)
    | DeleteSequenceItem(_, _, reply)
    | MoveSequenceItem(_, _, _, reply)
    | ReplaceSequenceItem(_, _, _, reply)
    | InsertText(_, _, _, reply)
    | DeleteRangeText(_, _, _, reply)
    | ReplaceRangeText(_, _, _, _, reply)
    | AppendText(_, _, reply)
    | AddOrMapMember(_, _, _, reply)
    | RemoveOrMapMember(_, _, _, reply)
    | RemoveOrMapKeyWithResult(_, _, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    AcquireFifoWorkQueueItem(_, reply) -> {
      process.send(reply, "")
      actor.continue(state)
    }
    AcquireFifoWorkQueueItemWithOutcome(_, outcome, reply) -> {
      process.send(outcome, fifo_work_queue_kernel.Aborted)
      process.send(reply, "")
      actor.continue(state)
    }
    TextCrdtAnchorAt(_, _, _, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    TreeCompatibility(_, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeHistoryEvidence(_, reply)
    | PendingSummaryEvidence(reply)
    | PendingCheckpoint(reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeRead(_, _, _, reply)
    | TreeMapGet(_, _, _, _, reply)
    | TreeArrayGet(_, _, _, _, reply)
    | TreeArrayGetView(_, _, _, _, _, reply)
    | TreeReadView(_, _, _, _, reply)
    | TreeMapGetView(_, _, _, _, _, reply)
    | TreeNodeReadView(_, _, _, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeNodeReferenceView(_, _, _, _, reply)
    | TreeNodeChildView(_, _, _, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeMapEntries(_, _, _, reply)
    | TreeMapEntriesView(_, _, _, _, reply)
    | TreeNodeMapEntriesView(_, _, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeArrayValues(_, _, _, reply) | TreeArrayValuesView(_, _, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeNodeArrayReferencesView(_, _, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    TreeRetainedSnapshot(_, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    GetVersions(_, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    LoadVersion(_, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    GetClaim(_, _, reply) -> {
      process.send(reply, Error(Nil))
      actor.continue(state)
    }
    HasClaim(_, _, reply)
    | TaskAssigned(_, _, reply)
    | TaskQueued(_, _, reply) -> {
      process.send(reply, False)
      actor.continue(state)
    }
    ClaimOnce(_, _, _, _, reply) | CompareAndSetClaim(_, _, _, _, reply) -> {
      process.send(reply, AlreadyPendingLocally)
      actor.continue(state)
    }
    VolunteerTask(_, _, reply) -> {
      process.send(reply, task_manager_kernel.DisconnectedBeforeAssignment)
      actor.continue(state)
    }
    CompleteTask(_, _, reply) -> {
      process.send(reply, Error("runtime is closing"))
      actor.continue(state)
    }
    TaskQueues(_, reply) -> {
      process.send(reply, [])
      actor.continue(state)
    }
    RebaseTreeOnto(_, _, _, reply)
    | MergeTree(_, _, _, _, reply)
    | DisposeTreeBranch(_, _, reply)
    | TreeEdit(_, _, _, reply)
    | TreeEditView(_, _, _, _, reply)
    | TreeNodeEditView(_, _, _, _, _, reply)
    | TreeTransactionBegin(_, _, _, _, reply)
    | TreeTransactionCommit(_, _, reply)
    | TreeTransactionAbort(_, _, reply)
    | FinishTreeTransactionCommit(_, _, reply)
    | RevertTree(_, _, _, _, reply)
    | DisposeTreeRevertible(_, _, _, reply)
    | TreeUpgradeSchema(_, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    ForkTree(_, _, _, reply) -> {
      process.send(reply, Error("tree runtime is closing"))
      actor.continue(state)
    }
    RetainTreeRevertible(_, _, _, _, _, reply) -> {
      process.send(reply, Error(tree_error.ClosedRuntime))
      actor.continue(state)
    }
    RegisterTreeRevertibleDisposal(_, _, reply)
    | RegisterTreeSettlement(_, _, _, _, _, reply) -> {
      process.send(reply, Error(tree_error.ClosedRuntime))
      actor.continue(state)
    }
    _ -> actor.continue(state)
  }
}

@target(erlang)
fn handle_open(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case state.active_tree_commit_delivery {
    Some(active) ->
      case msg {
        Shutdown -> {
          let state =
            abort_pending_summary(state)
            |> retire_transport_work
            |> retire_ordinary_delivery
          case state.channel {
            Some(channel) -> channel.close()
            None -> Nil
          }
          actor.continue(
            State(
              ..state,
              subscribers: [],
              tree_commit_subscribers: [],
              tree_commit_settlements: dict.new(),
              closing: True,
              channel: None,
              generation: state.generation + 1,
            ),
          )
        }
        RetainTreeRevertible(_, _, _, _, _, _)
        | RegisterTreeRevertibleDisposal(_, _, _)
        | RegisterTreeSettlement(_, _, _, _, _, _)
        | UnsubscribeTreeCommits(_, _)
        | TreeCommitSubscriberActive(_, _, _, _)
        | SubscribeTreeCommits(_, _, _, _)
        | SubscribeTreeEvents(_, _, _)
        | SubscribeCancellable(_, _, _)
        | TreeRevertibleStatusRequested(_, _, _, _)
        | TreeBranchStatus(_, _, _) -> handle_message(state, msg)
        OpenLiveTree(_, _, _, _) | SubscribeLiveTree(_, _, _, _, _, _) ->
          handle_message(state, msg)
        CreateLiveTree(_, _, _, _, reply) ->
          case process.subject_owner(reply) == Ok(active.worker) {
            True -> {
              process.send(reply, Error(tree_error.ReentrantEdit))
              actor.continue(state)
            }
            False ->
              actor.continue(
                State(..state, deferred_messages: [
                  msg,
                  ..state.deferred_messages
                ]),
              )
          }
        LiveTreeRequest(_, _, _, request, reply) ->
          case
            tree_live.writes(request),
            process.subject_owner(reply) == Ok(active.worker)
          {
            False, _ -> handle_message(state, msg)
            True, True -> {
              process.send(reply, Error(tree_error.ReentrantEdit))
              actor.continue(state)
            }
            True, False ->
              actor.continue(
                State(..state, deferred_messages: [
                  msg,
                  ..state.deferred_messages
                ]),
              )
          }
        ForkTree(_, _, _, reply) -> {
          process.send(
            reply,
            Error("tree operation is not allowed during commit delivery"),
          )
          actor.continue(state)
        }
        RebaseTreeOnto(_, _, _, reply)
        | MergeTree(_, _, _, _, reply)
        | DisposeTreeBranch(_, _, reply)
        | TreeTransactionBegin(_, _, _, _, reply)
        | RevertTree(_, _, _, _, reply)
        | TreeUpgradeSchema(_, _, _, reply) -> {
          process.send(
            reply,
            Error("tree operation is not allowed during commit delivery"),
          )
          actor.continue(state)
        }
        TreeTransactionCommit(_, _, reply)
        | TreeTransactionAbort(_, _, reply) ->
          case tree_transaction_reply_is_owner(state, reply) {
            True ->
              actor.continue(
                State(..state, deferred_messages: [
                  msg,
                  ..state.deferred_messages
                ]),
              )
            False -> {
              process.send(
                reply,
                Error("tree operation is not allowed during commit delivery"),
              )
              actor.continue(state)
            }
          }
        CommitDeliveryFinished(event_id) if event_id == active.event_id ->
          handle_message(state, msg)
        MonitoredProcessDown(process.ProcessDown(monitor, _, _))
          if monitor == active.monitor
        -> handle_message(state, msg)
        _ ->
          actor.continue(
            State(..state, deferred_messages: [msg, ..state.deferred_messages]),
          )
      }
    None ->
      case state.replaying_messages {
        [] -> handle_message(state, msg)
        [next, ..rest] -> {
          process.send(state.self, ReplayDeferred)
          let rest = case msg {
            ReplayDeferred -> rest
            _ -> list.append(rest, [msg])
          }
          handle_message(State(..state, replaying_messages: rest), next)
        }
      }
  }
}

@target(erlang)
fn handle_message(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    OrdinaryScopeActive(_, _, _, _, _) -> handle(state, msg)
    Heartbeat -> {
      let _ =
        process.send_after(
          state.self,
          heartbeat_interval_milliseconds,
          Heartbeat,
        )
      let state = case state.phase, state.channel {
        Ready(core, None), Some(channel) ->
          send_or_suspend(
            state,
            core,
            channel.push(
              "noop",
              socket.encode_noop(
                core.client_id,
                reference_sequence_number: core.last_seen_sequence_number,
              ),
            ),
          ).0
        Ready(_, None), None
        | Ready(_, Some(_)), _
        | Connecting(_), _
        | Reconnecting(_), _
        | SuspendedPendingTree(_, _), _
        | Failed(_), _
        -> state
      }
      actor.continue(state)
    }

    ReconnectTimedOut(client_id) ->
      case state.phase {
        Ready(core, Some(_)) if core.client_id == client_id ->
          case runtime_core.reconnect_barrier_active(core) {
            True -> {
              let reason = "Reconnect timed out before the old session closed."
              actor.continue(suspend_or_fail(state, reason))
            }
            False -> actor.continue(state)
          }
        _ -> actor.continue(state)
      }

    RetryReconnect(generation) -> {
      let state = case state.generation == generation, state.phase {
        True, Reconnecting(_) -> {
          let state = retire_transport_work(state)
          State(
            ..state,
            transport_work: Some(connect_transport(
              state.transport,
              state.self,
              generation,
            )),
          )
        }
        _, _ -> state
      }
      actor.continue(state)
    }

    OperationsSinceSummary(reply) -> {
      process.send(reply, read(state, 0, runtime_core.operations_since_summary))
      actor.continue(state)
    }

    SetAutoSummary(policy) ->
      // Arming waits for the next sequenced operation rather than happening
      // here: a document that is already past the threshold when the policy is
      // installed is the common case on a busy document, and the operation path
      // is the one place that knows the phase has settled.
      case state.seed {
        Some(seed) ->
          case runtime_core.seed_has_tree(seed) {
            True -> actor.continue(State(..state, auto_summary: None))
            False -> actor.continue(State(..state, auto_summary: policy))
          }
        None -> actor.continue(State(..state, auto_summary: policy))
      }

    MaybeSummarize -> {
      let state = State(..state, summary_armed: False)
      case
        state.phase,
        state.channel,
        state.auto_summary,
        state.pending_summary
      {
        Ready(core, None), Some(_), Some(policy), None ->
          case
            runtime_core.has_tree(core)
            || !runtime_core.wants_summary(core, policy)
          {
            True -> actor.continue(state)
            False ->
              case do_summarize(state, core, None) {
                Ok(state) -> actor.continue(state)
                Error(#(core, _reason)) ->
                  actor.continue(State(..state, phase: Ready(core, None)))
              }
          }
        Ready(_, None), Some(_), None, _
        | Ready(_, None), None, _, _
        | Ready(_, Some(_)), _, _, _
        | Connecting(_), _, _, _
        | Reconnecting(_), _, _, _
        | SuspendedPendingTree(_, _), _, _, _
        | Failed(_), _, _, _
        | _, _, _, Some(_)
        -> actor.continue(state)
      }
    }

    SummaryTimedOut(attempt_id) ->
      case state.summary_upload, state.pending_summary {
        Some(upload), _ if upload.attempt_id == attempt_id ->
          actor.continue(abort_pending_summary(state))
        _, Some(pending) if pending.attempt_id == attempt_id ->
          actor.continue(resolve_pending_summary(
            state,
            Error("summary publication was interrupted"),
          ))
        _, _ -> actor.continue(state)
      }

    SummaryStored(generation, attempt_id, outcome) ->
      actor.continue(finish_summary_upload(
        state,
        generation,
        attempt_id,
        outcome,
      ))

    OrdinaryDeliveryFinished(generation, event_id) ->
      case state.ordinary_delivery {
        Some(delivery)
          if generation == state.generation && event_id == delivery.event_id
        -> {
          let state = State(..state, ordinary_delivery: None)
          let state = case delivery.change {
            None -> fan_out_frozen(state, delivery.after_event)
            Some(#(address, selector, change)) ->
              start_tree_change_delivery(
                state,
                address,
                selector,
                change,
                list.map(delivery.after_event, fn(frozen) { frozen.0 }),
              )
          }
          actor.continue(state)
        }
        _ -> actor.continue(state)
      }

    ChannelReady(generation, channel) if generation != state.generation -> {
      channel.close()
      actor.continue(state)
    }
    ChannelReady(_, channel) ->
      case state.phase {
        SuspendedPendingTree(_, _) -> {
          channel.close()
          actor.continue(state)
        }
        Ready(core, _) | Reconnecting(core) -> {
          let last_seen = case state.phase {
            Reconnecting(_) -> Some(core.last_seen_sequence_number)
            _ -> None
          }
          let state = State(..state, channel: Some(channel))
          actor.continue(
            send_or_suspend(
              state,
              core,
              channel.push(
                "connect_document",
                socket.encode_connect_document(state.connect_message, last_seen),
              ),
            ).0,
          )
        }
        Connecting(_) -> {
          let state = State(..state, channel: Some(channel))
          case
            channel.push(
              "connect_document",
              socket.encode_connect_document(state.connect_message, None),
            )
          {
            Ok(Nil) -> actor.continue(state)
            Error(reason) -> actor.continue(suspend_or_fail(state, reason))
          }
        }
        Failed(_) -> {
          channel.close()
          actor.continue(state)
        }
      }

    ChannelFailed(generation, _) if generation != state.generation ->
      actor.continue(state)
    ChannelFailed(_, reason) ->
      actor.continue(connection_failed(
        state,
        "channel connect failed: " <> reason,
      ))

    ChannelClosed(generation, _) if generation != state.generation ->
      actor.continue(state)
    ChannelClosed(_, reason) ->
      case state.phase {
        Ready(core, _) -> actor.continue(begin_reconnect(state, core))
        Reconnecting(core) ->
          case state.channel {
            Some(_) -> actor.continue(begin_reconnect(state, core))
            None -> actor.continue(state)
          }
        SuspendedPendingTree(_, _) -> actor.continue(state)
        Connecting(_) | Failed(_) ->
          actor.continue(fail(state, "channel closed: " <> reason))
      }

    Inbound(generation, _, _) if generation != state.generation ->
      actor.continue(state)
    Inbound(_, event, payload) -> handle_inbound(state, event, payload)

    ResolveRoot(reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("resolve_root requires a ready document connection"),
          fn(core) {
            runtime_core.root_channel_address(core)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    ConnectionObservationRequested(reply) -> {
      let observation = case state.phase {
        Connecting(_) ->
          runtime_core.connection_observation(None, "connecting", None)
        Reconnecting(core) ->
          runtime_core.connection_observation(
            Some(core),
            "reconnecting",
            state.reconnect_error,
          )
        Ready(core, Some(_)) ->
          runtime_core.connection_observation(Some(core), "catching-up", None)
        Ready(core, None) ->
          runtime_core.connection_observation(Some(core), "ready", None)
        SuspendedPendingTree(core, reason) ->
          runtime_core.connection_observation(
            Some(core),
            "suspended",
            Some(reason),
          )
        Failed(reason) ->
          runtime_core.connection_observation(None, "failed", Some(reason))
      }
      process.send(reply, observation)
      actor.continue(state)
    }
    ResolveTree(value, view, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("resolve_tree requires a ready document connection"),
          fn(core) {
            runtime_core.resolve_tree(core, value, view)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    OpenTree(value, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("open_tree requires a ready document connection"),
          fn(core) {
            runtime_core.open_tree(core, value)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeCompatibility(address, selector, view, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree compatibility requires a ready document connection"),
          fn(core) {
            runtime_core.tree_compatibility_on(core, address, selector, view)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    ForkTree(address, selector, view, reply) ->
      case state.phase {
        Ready(core, None) ->
          case runtime_core.fork_tree(core, address, selector, view) {
            Error(error) -> {
              process.send(reply, Error(string.inspect(error)))
              actor.continue(state)
            }
            Ok(#(core, id)) -> {
              process.send(reply, Ok(tree_types.LocalCheckout(id)))
              actor.continue(State(..state, phase: Ready(core, None)))
            }
          }
        SuspendedPendingTree(_, reason) -> {
          process.send(reply, Error(reason))
          actor.continue(state)
        }
        Ready(_, Some(_)) | Connecting(_) | Reconnecting(_) | Failed(_) -> {
          process.send(
            reply,
            Error("tree fork requires a ready document connection"),
          )
          actor.continue(state)
        }
      }
    RebaseTreeOnto(address, source, target, reply) ->
      case state.phase {
        Ready(core, None) ->
          case runtime_core.rebase_tree_onto(core, address, source, target) {
            Error(error) -> {
              process.send(reply, Error(string.inspect(error)))
              actor.continue(state)
            }
            Ok(#(core, events)) -> {
              process.send(reply, Ok(Nil))
              actor.continue(fan_out_scoped(
                State(..state, phase: Ready(core, None)),
                events,
              ))
            }
          }
        SuspendedPendingTree(_, reason) -> {
          process.send(reply, Error(reason))
          actor.continue(state)
        }
        Ready(_, Some(_)) | Connecting(_) | Reconnecting(_) | Failed(_) -> {
          process.send(
            reply,
            Error("tree rebase requires a ready document connection"),
          )
          actor.continue(state)
        }
      }
    MergeTree(address, target, source, dispose_source, reply) ->
      case state.phase {
        Ready(core, None) ->
          case
            runtime_core.merge_tree(
              core,
              address,
              target,
              source,
              dispose_source,
            )
          {
            Error(error) -> {
              process.send(reply, Error(string.inspect(error)))
              actor.continue(state)
            }
            Ok(#(core, events, outbound)) -> {
              let #(next, outcome) = queue_or_send(state, core, None, outbound)
              let next = case dispose_source {
                True -> cleanup_tree_scope(next, address, source)
                False -> next
              }
              process.send(reply, outcome)
              actor.continue(fan_out_scoped(next, events))
            }
          }
        SuspendedPendingTree(_, reason) -> {
          process.send(reply, Error(reason))
          actor.continue(state)
        }
        Ready(_, Some(_)) | Connecting(_) | Reconnecting(_) | Failed(_) -> {
          process.send(
            reply,
            Error("tree merge requires a ready document connection"),
          )
          actor.continue(state)
        }
      }
    TreeBranchStatus(address, selector, reply) -> {
      process.send(reply, case phase_core(state.phase) {
        Some(core) ->
          case runtime_core.tree_branch_status(core, address, selector) {
            runtime_core.DocumentBranch -> tree_types.DocumentBranch
            runtime_core.BranchValid -> tree_types.BranchValid
            runtime_core.BranchDisposed -> tree_types.BranchDisposed
          }
        None -> tree_types.BranchDisposed
      })
      actor.continue(state)
    }
    DisposeTreeBranch(address, selector, reply) ->
      case phase_core(state.phase) {
        None -> {
          process.send(reply, Error("tree branch is disposed"))
          actor.continue(state)
        }
        Some(core) ->
          case runtime_core.dispose_tree_branch(core, address, selector) {
            Error(error) -> {
              process.send(reply, Error(string.inspect(error)))
              actor.continue(state)
            }
            Ok(core) -> {
              process.send(reply, Ok(Nil))
              actor.continue(cleanup_tree_scope(
                install_phase_core(state, core),
                address,
                selector,
              ))
            }
          }
      }
    TreeHistoryEvidence(address, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree history evidence requires a ready document connection"),
          fn(core) {
            runtime_core.tree_history_evidence(core, address)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    PendingSummaryEvidence(reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("summary evidence requires a ready document connection"),
          fn(core) {
            runtime_core.pending_summary_evidence(core)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    PendingCheckpoint(reply) -> {
      let #(state, outcome) = flush_outbound_now(state)
      let checkpoint = case outcome, state.phase {
        Ok(Nil), Ready(core, None)
        | Ok(Nil), Reconnecting(core)
        | Ok(Nil), SuspendedPendingTree(core, _)
        ->
          recovery.capture(
            core,
            tenant: state.connect_message.tenant_id,
            document: state.connect_message.document_id,
          )
        Error(reason), _ -> Error(reason)
        _, _ -> Error("checkpoint requires a settled document connection")
      }
      process.send(reply, checkpoint)
      actor.continue(state)
    }
    TreeRead(address, selector, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_read_on(core, address, selector, path)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeRetainedSnapshot(address, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree retained snapshot requires a ready document connection"),
          fn(core) {
            runtime_core.tree_retained_snapshot(core, address)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeMapGet(address, selector, path, key, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree map read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_map_get_on(core, address, selector, path, key)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeMapEntries(address, selector, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree map read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_map_entries_on(core, address, selector, path)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeArrayGet(address, selector, path, index, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree array read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_array_get_on(core, address, selector, path, index)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeReadView(address, selector, view, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_read_view_on(core, address, selector, view, path)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeNodeReferenceView(address, selector, view, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeNodeReadView(address, selector, view, reference, relative_path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeNodeChildView(address, selector, view, reference, relative_path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeNodeArrayReferencesView(address, selector, view, reference, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeNodeMapEntriesView(address, selector, view, reference, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeArrayValues(address, selector, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree array read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_array_values_on(core, address, selector, path)
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeArrayGetView(address, selector, view, path, index, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeArrayValuesView(address, selector, view, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeMapGetView(address, selector, view, path, key, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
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
        ),
      )
      actor.continue(state)
    }
    TreeMapEntriesView(address, selector, view, path, reply) -> {
      process.send(
        reply,
        read_transaction_tree(
          state,
          address,
          reply,
          Error("tree map read requires a ready document connection"),
          fn(core) {
            runtime_core.tree_map_entries_view_on(
              core,
              address,
              selector,
              view,
              path,
            )
            |> result.map_error(string.inspect)
          },
        ),
      )
      actor.continue(state)
    }
    TreeEdit(address, selector, operation, reply) ->
      case transaction_tree_access(state, address, reply) {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(Nil) ->
          case state.phase {
            Ready(core, None) ->
              case
                runtime_core.submit_tree_edits_on(core, address, selector, [
                  operation,
                ])
              {
                Error(error) -> {
                  process.send(reply, Error(string.inspect(error)))
                  actor.continue(state)
                }
                Ok(#(core, events, outbound)) -> {
                  let #(next, outcome) =
                    queue_or_send(state, core, None, outbound)
                  process.send(reply, case next.phase {
                    Reconnecting(_) -> Ok(Nil)
                    _ -> outcome
                  })
                  actor.continue(fan_out_scoped(next, events))
                }
              }
            Ready(_, Some(_)) | Reconnecting(_) -> {
              process.send(
                reply,
                Error("tree edit requires a ready document connection"),
              )
              actor.continue(state)
            }
            SuspendedPendingTree(_, reason) -> {
              process.send(reply, Error(reason))
              actor.continue(state)
            }
            Connecting(_) | Failed(_) -> {
              process.send(
                reply,
                Error("tree edit requires a ready document connection"),
              )
              actor.continue(state)
            }
          }
      }
    TreeEditView(address, selector, view, operation, reply) ->
      case transaction_tree_access(state, address, reply) {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(Nil) ->
          case state.phase {
            Ready(core, None) ->
              case
                runtime_core.submit_tree_edits_view_on(
                  core,
                  address,
                  selector,
                  view,
                  [operation],
                )
              {
                Error(error) -> {
                  process.send(reply, Error(string.inspect(error)))
                  actor.continue(state)
                }
                Ok(#(core, events, outbound)) -> {
                  let #(next, outcome) =
                    queue_or_send(state, core, None, outbound)
                  process.send(reply, case next.phase {
                    Reconnecting(_) -> Ok(Nil)
                    _ -> outcome
                  })
                  actor.continue(fan_out_scoped(next, events))
                }
              }
            Ready(_, Some(_)) | Reconnecting(_) -> {
              process.send(
                reply,
                Error("tree edit requires a ready document connection"),
              )
              actor.continue(state)
            }
            SuspendedPendingTree(_, reason) -> {
              process.send(reply, Error(reason))
              actor.continue(state)
            }
            Connecting(_) | Failed(_) -> {
              process.send(
                reply,
                Error("tree edit requires a ready document connection"),
              )
              actor.continue(state)
            }
          }
      }
    TreeNodeEditView(address, selector, view, reference, edit, reply) ->
      case transaction_tree_access(state, address, reply) {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(Nil) ->
          case state.phase {
            Ready(core, None) ->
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
                Error(error) -> {
                  process.send(reply, Error(string.inspect(error)))
                  actor.continue(state)
                }
                Ok(#(core, events, outbound)) -> {
                  let #(next, outcome) =
                    queue_or_send(state, core, None, outbound)
                  process.send(reply, case next.phase {
                    Reconnecting(_) -> Ok(Nil)
                    _ -> outcome
                  })
                  actor.continue(fan_out_scoped(next, events))
                }
              }
            Ready(_, Some(_)) | Reconnecting(_) -> {
              process.send(
                reply,
                Error("tree node edit requires a ready document connection"),
              )
              actor.continue(state)
            }
            SuspendedPendingTree(_, reason) -> {
              process.send(reply, Error(reason))
              actor.continue(state)
            }
            Connecting(_) | Failed(_) -> {
              process.send(
                reply,
                Error("tree node edit requires a ready document connection"),
              )
              actor.continue(state)
            }
          }
      }
    CreateLiveTree(store, stored, initial, view, reply) ->
      handle_create_live_tree(state, store, stored, initial, view, reply)
    OpenLiveTree(marker, view, inspect, reply) -> {
      let opened = {
        use core <- result.try(case state.phase {
          Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
            Ok(core)
          Connecting(_) -> Error(tree_error.NotReady)
          Failed(reason) -> Error(tree_error.TransportFailed(reason))
        })
        use address <- result.try(runtime_core.live_tree_address(core, marker))
        use _ <- result.try(
          transaction_tree_access(state, address, reply)
          |> result.map_error(tree_error.TransactionConflict),
        )
        let core = case core.live_namespace {
          None -> runtime_core.Core(..core, live_namespace: Some(id.uuid_v4()))
          Some(_) -> core
        }
        runtime_core.open_live_tree(core, marker, view, inspect)
      }
      case opened {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(#(core, address, token)) -> {
          process.send(reply, Ok(#(address, token)))
          actor.continue(install_phase_core(state, core))
        }
      }
    }
    LiveTreeRequest(address, selector, view, request, reply) ->
      handle_live_tree_request(state, address, selector, view, request, reply)
    FinishLiveTreeTransaction(core, outcome, reply) ->
      finish_live_tree_transaction(state, core, outcome, reply)
    SubscribeLiveTree(address, selector, view, token, handler, reply) -> {
      let checked = {
        use _ <- result.try(
          transaction_tree_access(state, address, reply)
          |> result.map_error(tree_error.TransactionConflict),
        )
        read(state, Error(tree_error.NotReady), fn(core) {
          runtime_core.live_request(
            core,
            address,
            selector,
            view,
            tree_live.RootRead(token),
          )
        })
      }
      case checked {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(_) -> {
          let id = state.next_tree_commit_subscription_id
          process.send(reply, Ok(SubscriptionToken(state.self, id)))
          actor.continue(
            State(
              ..state,
              tree_commit_subscribers: [
                TreeCommitSubscriber(
                  id,
                  address,
                  selector,
                  handler,
                  Some(token),
                ),
                ..state.tree_commit_subscribers
              ],
              next_tree_commit_subscription_id: id + 1,
            ),
          )
        }
      }
    }
    TreeTransactionBegin(address, selector, view, constraints, reply) ->
      handle_tree_transaction_begin(
        state,
        address,
        selector,
        view,
        constraints,
        reply,
      )
    TreeTransactionCommit(address, selector, reply) ->
      handle_tree_transaction_commit(state, address, selector, reply)
    TreeTransactionAbort(address, selector, reply) ->
      handle_tree_transaction_abort(state, address, selector, reply)
    FinishTreeTransactionCommit(core, send_outcome, reply) ->
      finish_tree_transaction_commit(state, core, send_outcome, reply)
    MonitoredProcessDown(down) -> handle_monitored_process_down(state, down)
    SubscribeTreeCommits(address, selector, handler, reply) -> {
      let id = state.next_tree_commit_subscription_id
      let token = SubscriptionToken(state.self, id)
      process.send(reply, token)
      actor.continue(
        State(
          ..state,
          tree_commit_subscribers: [
            TreeCommitSubscriber(
              id,
              address,
              selector,
              CommitHandler(handler),
              None,
            ),
            ..state.tree_commit_subscribers
          ],
          next_tree_commit_subscription_id: id + 1,
        ),
      )
    }
    UnsubscribeTreeCommits(token, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..state,
          subscribers: list.filter(state.subscribers, fn(subscriber) {
            subscriber.3 != Some(token.id)
          }),
          tree_commit_subscribers: list.filter(
            state.tree_commit_subscribers,
            fn(subscriber) { subscriber.id != token.id },
          ),
        ),
      )
    }
    TreeCommitSubscriberActive(id, address, selector, reply) -> {
      process.send(
        reply,
        list.any(state.tree_commit_subscribers, fn(subscriber) {
          subscriber.id == id
          && subscriber.address == address
          && subscriber.selector == selector
        }),
      )
      actor.continue(state)
    }
    RetainTreeRevertible(address, selector, revision, kind, event_id, reply) ->
      handle_retain_tree_revertible(
        state,
        address,
        selector,
        revision,
        kind,
        event_id,
        reply,
      )
    RegisterTreeRevertibleDisposal(revertible, handler, reply) ->
      handle_register_tree_revertible_disposal(
        state,
        revertible,
        handler,
        reply,
      )
    RegisterTreeSettlement(
      address,
      selector,
      revision,
      event_id,
      handler,
      reply,
    ) ->
      handle_register_tree_settlement(
        state,
        address,
        selector,
        revision,
        event_id,
        handler,
        reply,
      )
    TreeRevertibleStatusRequested(address, selector, id, reply) -> {
      let status = case phase_core(state.phase) {
        Some(core) ->
          case
            runtime_core.tree_revertible_is_valid_on(
              core,
              address,
              selector,
              id,
            )
          {
            True -> RevertibleValid
            False -> RevertibleDisposed
          }
        None -> RevertibleDisposed
      }
      process.send(reply, status)
      actor.continue(state)
    }
    DisposeTreeRevertible(address, selector, id, reply) ->
      handle_dispose_tree_revertible(state, address, selector, id, reply)
    RevertTree(address, selector, id, dispose, reply) ->
      handle_revert_tree(state, address, selector, id, dispose, reply)
    CommitDeliveryFinished(event_id) ->
      finish_tree_commit_delivery(state, event_id, None)
    ReplayDeferred -> actor.continue(state)
    FlushOutbound -> flush_outbound(state)
    TreeUpgradeSchema(address, selector, view, reply) ->
      case transaction_tree_access(state, address, reply) {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(Nil) ->
          case state.phase {
            Ready(core, None) ->
              case
                runtime_core.submit_tree_upgrade_on(
                  core,
                  address,
                  selector,
                  view,
                )
              {
                Error(error) -> {
                  process.send(reply, Error(string.inspect(error)))
                  actor.continue(state)
                }
                Ok(#(core, events, outbound)) -> {
                  let #(next, outcome) =
                    queue_or_send(state, core, None, outbound)
                  process.send(reply, case next.phase {
                    Reconnecting(_) -> Ok(Nil)
                    _ -> outcome
                  })
                  actor.continue(fan_out_scoped(next, events))
                }
              }
            Ready(_, Some(_)) | Reconnecting(_) -> {
              process.send(
                reply,
                Error("tree upgrade requires a ready document connection"),
              )
              actor.continue(state)
            }
            SuspendedPendingTree(_, reason) -> {
              process.send(reply, Error(reason))
              actor.continue(state)
            }
            Connecting(_) | Failed(_) -> {
              process.send(
                reply,
                Error("tree upgrade requires a ready document connection"),
              )
              actor.continue(state)
            }
          }
      }
    Put(address, key, value) ->
      edit(state, fn(core) { runtime_core.set(core, address, key, value) })
    PutChecked(address, key, value, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.set(core, address, key, value) },
        "SharedMap set",
      )
    Remove(address, key) ->
      edit(state, fn(core) { runtime_core.delete(core, address, key) })
    RemoveChecked(address, key, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.delete(core, address, key) },
        "SharedMap delete",
      )
    RemoveAll(address) ->
      edit(state, fn(core) { runtime_core.clear(core, address) })
    IncrementCounter(address, amount) ->
      edit(state, fn(core) { runtime_core.increment(core, address, amount) })
    UpdatePnCounter(address, amount) ->
      edit(state, fn(core) {
        runtime_core.pn_counter_update(core, address, amount)
      })
    IncrementGCounter(address, amount, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.g_counter_increment(core, address, amount) },
        "grow-only counter increment",
      )
    SetMvRegister(address, value) ->
      edit(state, fn(core) {
        runtime_core.mv_register_set(core, address, value)
      })
    SetLwwRegister(address, value, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.lww_register_set(
            core,
            address,
            value,
            now_milliseconds(),
          )
        },
        "LWW-register set",
      )
    SetLwwMap(address, key, value, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.lww_map_set(
            core,
            address,
            key,
            value,
            now_milliseconds(),
          )
        },
        "LWW-map set",
      )
    RemoveLwwMap(address, key, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.lww_map_remove(core, address, key, now_milliseconds())
        },
        "LWW-map remove",
      )
    SetPactMap(address, key, value) ->
      edit(state, fn(core) {
        runtime_core.pact_map_set(core, address, key, value)
      })
    DeletePactMap(address, key) ->
      edit(state, fn(core) { runtime_core.pact_map_delete(core, address, key) })
    AddFifoWorkQueueItem(address, value) ->
      edit(state, fn(core) {
        runtime_core.fifo_work_queue_add(core, address, value)
      })
    AcquireFifoWorkQueueItem(address, reply) ->
      handle_fifo_work_queue_acquire(state, address, reply)
    AcquireFifoWorkQueueItemWithOutcome(address, outcome, reply) ->
      handle_fifo_work_queue_acquire_with_outcome(
        state,
        address,
        outcome,
        reply,
      )
    CompleteFifoWorkQueueItem(address, acquire_id) ->
      edit(state, fn(core) {
        runtime_core.fifo_work_queue_complete(core, address, acquire_id)
      })
    ReleaseFifoWorkQueueItem(address, acquire_id) ->
      edit(state, fn(core) {
        runtime_core.fifo_work_queue_release(core, address, acquire_id)
      })
    InsertSequenceItem(address, index, value, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.sequence_crdt_insert(core, address, index, value)
        },
        "sequence insert",
      )
    DeleteSequenceItem(address, index, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.sequence_crdt_delete(core, address, index) },
        "sequence delete",
      )
    MoveSequenceItem(address, from_index, to_index, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.sequence_crdt_move(core, address, from_index, to_index)
        },
        "sequence move",
      )
    ReplaceSequenceItem(address, index, value, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.sequence_crdt_replace(core, address, index, value)
        },
        "sequence replace",
      )
    InsertText(address, index, value, reply) ->
      edit_text_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.text_crdt_insert(core, address, index, value) },
        "text insert",
      )
    DeleteRangeText(address, start, end, reply) ->
      edit_text_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.text_crdt_delete_range(core, address, start, end)
        },
        "text delete_range",
      )
    ReplaceRangeText(address, start, end, value, reply) ->
      edit_text_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.text_crdt_replace_range(core, address, start, end, value)
        },
        "text replace_range",
      )
    AppendText(address, value, reply) ->
      edit_text_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.text_crdt_append(core, address, value) },
        "text append",
      )
    SubmitJsonOt(address, components) ->
      edit(state, fn(core) {
        runtime_core.submit_json_ot(core, address, components)
      })
    SubmitRichTextOt(address, delta) ->
      edit(state, fn(core) {
        runtime_core.submit_rich_text_ot(core, address, delta)
      })
    IncrementOrMap(address, key, amount) ->
      edit(state, fn(core) {
        runtime_core.or_map_increment(core, address, key, amount)
      })
    SetOrMapKey(address, key, value) ->
      edit(state, fn(core) {
        runtime_core.or_map_set(core, address, key, value, now_milliseconds())
      })
    SetMvRegisterOrMapKey(address, key, value) ->
      edit(state, fn(core) {
        runtime_core.or_map_set_mv_register(core, address, key, value)
      })
    RemoveOrMapKey(address, key) ->
      edit(state, fn(core) { runtime_core.or_map_remove(core, address, key) })
    AddOrMapMember(address, key, member, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.or_map_add_member(core, address, key, member) },
        "OR-map member add",
      )
    RemoveOrMapMember(address, key, member, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) {
          runtime_core.or_map_remove_member(core, address, key, member)
        },
        "OR-map member removal",
      )
    RemoveOrMapKeyWithResult(address, key, reply) ->
      edit_sequence_crdt_with_result(
        state,
        reply,
        fn(core) { runtime_core.or_map_remove(core, address, key) },
        "OR-map key removal",
      )
    AddOrSetElement(address, element) ->
      edit(state, fn(core) { runtime_core.or_set_add(core, address, element) })
    RemoveOrSetElement(address, element) ->
      edit(state, fn(core) {
        runtime_core.or_set_remove(core, address, element)
      })
    AddGSetElement(address, element) ->
      edit(state, fn(core) { runtime_core.g_set_add(core, address, element) })
    AddTwoPSetElement(address, element) ->
      edit(state, fn(core) {
        runtime_core.two_p_set_add(core, address, element)
      })
    RemoveTwoPSetElement(address, element) ->
      edit(state, fn(core) {
        runtime_core.two_p_set_remove(core, address, element)
      })
    WriteRegister(address, key, value) ->
      edit(state, fn(core) {
        runtime_core.register_map_write(core, address, key, value)
      })
    VolunteerTask(address, task_id, reply) ->
      handle_task_volunteer(state, address, task_id, reply)
    AbandonTask(address, task_id) ->
      edit(state, fn(core) {
        runtime_core.task_manager_abandon(core, address, task_id)
      })
    CompleteTask(address, task_id, reply) ->
      handle_task_complete(state, address, task_id, reply)
    ClaimOnce(address, key, value, outcome, reply) ->
      handle_claim_submit(state, address, key, outcome, reply, fn(core) {
        runtime_core.claim_once(core, address, key, value)
      })
    CompareAndSetClaim(address, key, value, outcome, reply) ->
      handle_claim_submit(state, address, key, outcome, reply, fn(core) {
        runtime_core.compare_and_set_claim(core, address, key, value)
      })

    CreateMap(reply) -> create_channel(state, reply, InitMap, "create_map")
    CreateCounter(reply) ->
      create_channel(state, reply, InitCounter, "create_counter")
    CreatePnCounter(reply) ->
      create_channel(state, reply, InitPnCounter, "create_pn_counter")
    CreateGCounter(reply) ->
      create_channel(state, reply, InitGCounter, "create_g_counter")
    CreateMvRegister(reply) ->
      create_channel(state, reply, InitMvRegister, "create_mv_register")
    CreateLwwRegister(reply) ->
      create_channel(state, reply, InitLwwRegister, "create_lww_register")
    CreateLwwMap(reply) ->
      create_channel(state, reply, InitLwwMap, "create_lww_map")
    CreatePactMap(reply) ->
      create_channel(state, reply, InitPactMap, "create_pact_map")
    CreateFifoWorkQueue(reply) ->
      create_channel(state, reply, InitFifoWorkQueue, "create_fifo_work_queue")
    CreateOrMap(mode, reply) ->
      create_channel(state, reply, InitOrMap(mode), "create_or_map")
    CreateOrSet(reply) ->
      create_channel(state, reply, InitOrSet, "create_or_set")
    CreateGSet(reply) -> create_channel(state, reply, InitGSet, "create_g_set")
    CreateSequenceCrdt(reply) ->
      create_channel(state, reply, InitSequenceCrdt, "create_sequence_crdt")
    CreateTextCrdt(reply) ->
      create_channel(state, reply, InitTextCrdt, "create_text_crdt")
    CreateDirectory(reply) ->
      create_channel(state, reply, InitDirectory, "create_directory")
    DirectorySet(address, path, key, value) ->
      edit(state, fn(core) {
        runtime_core.directory_set(core, address, path, key, value)
      })
    DirectoryDelete(address, path, key) ->
      edit(state, fn(core) {
        runtime_core.directory_delete(core, address, path, key)
      })
    DirectoryClear(address, path) ->
      edit(state, fn(core) { runtime_core.directory_clear(core, address, path) })
    DirectoryCreateSubdirectory(address, path, name) ->
      edit(state, fn(core) {
        runtime_core.directory_create_subdirectory(core, address, path, name)
      })
    DirectoryDeleteSubdirectory(address, path, name) ->
      edit(state, fn(core) {
        runtime_core.directory_delete_subdirectory(core, address, path, name)
      })
    CreateTwoPSet(reply) ->
      create_channel(state, reply, InitTwoPSet, "create_two_p_set")
    CreateRegisterMap(reply) ->
      create_channel(state, reply, InitRegisterMap, "create_register_map")
    CreateClaims(reply) ->
      create_channel(state, reply, InitClaims, "create_claims")
    CreateJsonOt(reply) ->
      create_channel(state, reply, InitJsonOt, "create_json_ot")
    CreateRichTextOt(reply) ->
      create_channel(state, reply, InitRichTextOt, "create_rich_text_ot")
    CreateTaskManager(reply) ->
      create_channel(state, reply, InitTaskManager, "create_task_manager")
    CreateDataStore(reply) -> create_data_store_in_actor(state, reply)
    TrySetAlias(store_id, alias, reply) ->
      try_set_alias_in_actor(state, store_id, alias, reply)
    DataStoreRoot(store_id, reply) -> {
      let address = store_id <> "/root"
      process.send(
        reply,
        read(
          state,
          Error("data_store_root requires a ready document connection"),
          fn(core) {
            use _ <- result.try(
              runtime_core.require_channel_type(core, address, MapChannel)
              |> result.map_error(string.inspect),
            )
            Ok(address)
          },
        ),
      )
      actor.continue(state)
    }
    CreateMapIn(store_id, reply) ->
      create_channel_in_actor(state, reply, store_id, InitMap, "create_map_in")
    CreateTree(stored, initial_root, view, reply) ->
      create_tree_in_actor(
        state,
        reply,
        stored,
        initial_root,
        view,
        fn(core) { runtime_core.new_channel_address(core, id.uuid_v4()) },
        "create_tree",
      )
    CreateTreeIn(store_id, stored, initial_root, view, reply) ->
      create_tree_in_actor(
        state,
        reply,
        stored,
        initial_root,
        view,
        fn(core) {
          runtime_core.new_channel_address_in(core, store_id, id.uuid_v4())
        },
        "create_tree_in",
      )

    ResolveAddress(address, reply) -> {
      let known = read(state, False, runtime_core.has_channel(_, address))
      let result = case known {
        True -> Ok(Nil)
        False ->
          Error(
            "unresolved handle: no channel at address "
            <> address
            <> " (a foreign attach may still be in flight; retry)",
          )
      }
      process.send(reply, result)
      actor.continue(state)
    }
    BindHandle(source, value, reply) -> {
      let resolved =
        read(
          state,
          Error("handle binding requires a ready document connection"),
          fn(core) {
            runtime_core.bind_handle(core, source, value)
            |> result.map_error(string.inspect)
          },
        )
      process.send(reply, resolved)
      actor.continue(state)
    }
    ResolveHandleAddress(value, reply) -> {
      let resolved =
        read(
          state,
          Error("resolve requires a ready document connection"),
          fn(core) {
            runtime_core.resolve_handle_address(core, value)
            |> result.map_error(string.inspect)
          },
        )
      process.send(reply, resolved)
      actor.continue(state)
    }
    ResolveTypedHandle(value, expected, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("resolve requires a ready document connection"),
          fn(core) {
            runtime_core.resolve_typed_handle(core, value, expected)
            |> result.map_error(runtime_core.typed_resolution_error)
          },
        ),
      )
      actor.continue(state)
    }
    CheckLiveTreeOwner(address, token, reply) -> {
      let owned =
        read(state, False, runtime_core.owns_live_tree(_, address, token))
      process.send(reply, case owned {
        True -> Ok(Nil)
        False -> Error("tree belongs to another document runtime")
      })
      actor.continue(state)
    }
    ResolveSequenceCrdt(address, reply) -> {
      process.send(reply, resolve_sequence_crdt_address(state, address))
      actor.continue(state)
    }
    ResolveTextCrdt(address, reply) -> {
      process.send(reply, resolve_text_crdt_address(state, address))
      actor.continue(state)
    }

    Summarize(reply) -> handle_summarize(state, reply)

    GetVersions(count, reply) -> {
      process.send(reply, fetch_document_versions(state, count))
      actor.continue(state)
    }
    LoadVersion(handle, reply) -> {
      process.send(reply, fetch_version_blob(state, handle))
      actor.continue(state)
    }

    GetValue(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.get(_, address, key)),
      )
      actor.continue(state)
    }
    GetCounterValue(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.counter_value(_, address)),
      )
      actor.continue(state)
    }
    GetPnCounterValue(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.pn_counter_value(_, address)),
      )
      actor.continue(state)
    }
    GetGCounterValue(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.g_counter_value(_, address)),
      )
      actor.continue(state)
    }
    GetMvRegisterValues(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.mv_register_values(_, address)),
      )
      actor.continue(state)
    }
    GetLwwMap(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.lww_map_get(_, address, key)),
      )
      actor.continue(state)
    }
    GetLwwMapEntries(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.lww_map_entries(_, address)),
      )
      actor.continue(state)
    }
    GetLwwMapKeys(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.lww_map_keys(_, address)),
      )
      actor.continue(state)
    }
    GetLwwRegisterValue(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.lww_register_value(_, address)),
      )
      actor.continue(state)
    }
    GetPactMapValue(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.pact_map_get(_, address, key)),
      )
      actor.continue(state)
    }
    GetPactMapKeys(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.pact_map_keys(_, address)),
      )
      actor.continue(state)
    }
    GetPactMapPending(address, key, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.pact_map_is_pending(_, address, key)),
      )
      actor.continue(state)
    }
    GetPactMapPendingDetails(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.pact_map_pending(_, address, key)),
      )
      actor.continue(state)
    }
    GetPactMapAccepted(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.pact_map_get_with_details(
          _,
          address,
          key,
        )),
      )
      actor.continue(state)
    }
    GetFifoWorkQueueSize(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.fifo_work_queue_size(_, address)),
      )
      actor.continue(state)
    }
    GetFifoWorkQueueItems(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.fifo_work_queue_items(_, address)),
      )
      actor.continue(state)
    }
    GetFifoWorkQueueJobs(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.fifo_work_queue_jobs(_, address)),
      )
      actor.continue(state)
    }
    GetJsonOtView(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.json_ot_view(_, address)),
      )
      actor.continue(state)
    }
    GetRichTextOtView(address, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.rich_text_ot_view(_, address)),
      )
      actor.continue(state)
    }
    GetOrMapValue(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.or_map_value(_, address, key)),
      )
      actor.continue(state)
    }
    GetOrMapEntries(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.or_map_entries(_, address)),
      )
      actor.continue(state)
    }
    GetOrMapKeys(address, reply) -> {
      process.send(reply, read(state, [], runtime_core.or_map_keys(_, address)))
      actor.continue(state)
    }
    OrSetContains(address, element, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.or_set_contains(_, address, element)),
      )
      actor.continue(state)
    }
    GetOrSetValues(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.or_set_values(_, address)),
      )
      actor.continue(state)
    }
    GSetContains(address, element, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.g_set_contains(_, address, element)),
      )
      actor.continue(state)
    }
    GetGSetValues(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.g_set_values(_, address)),
      )
      actor.continue(state)
    }
    GetSequenceValues(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.sequence_crdt_values(_, address)),
      )
      actor.continue(state)
    }
    GetSequenceLength(address, reply) -> {
      process.send(
        reply,
        read(state, 0, runtime_core.sequence_crdt_length(_, address)),
      )
      actor.continue(state)
    }
    GetTextValue(address, reply) -> {
      process.send(
        reply,
        read(state, "", runtime_core.text_crdt_value(_, address)),
      )
      actor.continue(state)
    }
    GetTextLength(address, reply) -> {
      process.send(
        reply,
        read(state, 0, runtime_core.text_crdt_length(_, address)),
      )
      actor.continue(state)
    }
    GetTextSnapshot(address, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("text_crdt_snapshot requires a ready document connection"),
          runtime_core.text_crdt_snapshot(_, address),
        ),
      )
      actor.continue(state)
    }
    GetTextSubstring(address, start, end, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("text_crdt_substring requires a ready document connection"),
          runtime_core.text_crdt_substring(_, address, start, end),
        ),
      )
      actor.continue(state)
    }
    TextCrdtAnchorAt(address, index, bias, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("text_crdt_anchor_at requires a ready document connection"),
          runtime_core.text_crdt_anchor_at(_, address, index, bias),
        ),
      )
      actor.continue(state)
    }
    TextCrdtResolveAnchor(address, anchor, reply) -> {
      process.send(
        reply,
        read(
          state,
          Error("text_crdt_resolve_anchor requires a ready document connection"),
          runtime_core.text_crdt_resolve_anchor(_, address, anchor),
        ),
      )
      actor.continue(state)
    }
    DirectoryGet(address, path, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.directory_get(
          _,
          address,
          path,
          key,
        )),
      )
      actor.continue(state)
    }
    DirectoryEntries(address, path, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.directory_entries(_, address, path)),
      )
      actor.continue(state)
    }
    DirectorySubdirectories(address, path, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.directory_subdirectories(_, address, path)),
      )
      actor.continue(state)
    }
    DirectoryHasSubdirectory(address, path, name, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.directory_has_subdirectory(
          _,
          address,
          path,
          name,
        )),
      )
      actor.continue(state)
    }
    TwoPSetContains(address, element, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.two_p_set_contains(_, address, element)),
      )
      actor.continue(state)
    }
    GetTwoPSetValues(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.two_p_set_values(_, address)),
      )
      actor.continue(state)
    }
    GetRegisterValue(address, key, policy, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.register_map_read(
          _,
          address,
          key,
          policy,
        )),
      )
      actor.continue(state)
    }
    GetRegisterVersions(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.register_map_versions(
          _,
          address,
          key,
        )),
      )
      actor.continue(state)
    }
    GetRegisterKeys(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.register_map_keys(_, address)),
      )
      actor.continue(state)
    }
    GetClaim(address, key, reply) -> {
      process.send(
        reply,
        read(state, Error(Nil), runtime_core.get_claim(_, address, key)),
      )
      actor.continue(state)
    }
    HasClaim(address, key, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.has_claim(_, address, key)),
      )
      actor.continue(state)
    }
    TaskAssigned(address, task_id, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.task_manager_assigned(
          _,
          address,
          task_id,
        )),
      )
      actor.continue(state)
    }
    TaskQueued(address, task_id, reply) -> {
      process.send(
        reply,
        read(state, False, runtime_core.task_manager_queued(_, address, task_id)),
      )
      actor.continue(state)
    }
    TaskQueues(address, reply) -> {
      process.send(
        reply,
        read(state, [], runtime_core.task_manager_queues(_, address)),
      )
      actor.continue(state)
    }
    GetEntries(address, reply) -> {
      process.send(reply, read(state, [], runtime_core.entries(_, address)))
      actor.continue(state)
    }
    GetKeys(address, reply) -> {
      process.send(reply, read(state, [], runtime_core.keys(_, address)))
      actor.continue(state)
    }
    GetSize(address, reply) -> {
      process.send(reply, read(state, 0, runtime_core.size(_, address)))
      actor.continue(state)
    }
    IsSynced(reply) -> {
      let #(state, _) = flush_outbound_now(state)
      let synced = case state.phase {
        Ready(core, None) -> runtime_core.is_synced(core)
        _ -> False
      }
      process.send(reply, synced)
      actor.continue(state)
    }

    ClientId(reply) -> {
      process.send(reply, client_id_of(state))
      actor.continue(state)
    }

    Subscribe(address, subscriber) ->
      actor.continue(
        State(..state, subscribers: [
          #(address, tree_types.DocumentCheckout, subscriber, None),
          ..state.subscribers
        ]),
      )
    SubscribeTreeEvents(address, selector, subscriber) ->
      actor.continue(
        State(..state, subscribers: [
          #(address, selector, subscriber, None),
          ..state.subscribers
        ]),
      )
    SubscribeCancellable(address, subscriber, reply) -> {
      let id = state.next_tree_commit_subscription_id
      process.send(reply, Ok(SubscriptionToken(state.self, id)))
      actor.continue(
        State(..state, next_tree_commit_subscription_id: id + 1, subscribers: [
          #(address, tree_types.DocumentCheckout, subscriber, Some(id)),
          ..state.subscribers
        ]),
      )
    }

    SubmitRipple(ripple_type, content) -> {
      // Fire-and-forget: push straight to the channel, no kernel/in-flight
      // bookkeeping. No-operation until a handshake has assigned a client id.
      let state = case state.phase, state.channel {
        Ready(core, _), Some(channel) | Reconnecting(core), Some(channel) ->
          send_or_suspend(
            state,
            core,
            channel.push(
              "submitSignal",
              socket.encode_submit_ripple(
                client_id: core.client_id,
                ripple_type: ripple_type,
                content: content,
              ),
            ),
          ).0
        _, _ -> state
      }
      actor.continue(state)
    }

    SubscribeRipple(subscriber) ->
      actor.continue(
        State(..state, ripple_subscribers: [
          subscriber,
          ..state.ripple_subscribers
        ]),
      )

    SubmitPresence(event, payload) -> {
      let state = case state.phase, state.channel {
        Ready(core, _), Some(channel) | Reconnecting(core), Some(channel) ->
          send_or_suspend(state, core, channel.push(event, payload)).0
        Connecting(_), Some(channel) -> {
          case channel.push(event, payload) {
            Ok(Nil) -> state
            Error(reason) -> suspend_or_fail(state, reason)
          }
        }
        _, _ -> state
      }
      actor.continue(state)
    }

    SubscribePresence(subscriber) ->
      actor.continue(
        State(..state, presence_subscribers: [
          subscriber,
          ..state.presence_subscribers
        ]),
      )

    AwaitReady(reply) if state.recovery_waiters != None -> {
      case state.phase {
        Failed(reason) | SuspendedPendingTree(_, reason) -> {
          process.send(reply, Error(reason))
          actor.continue(state)
        }
        _ ->
          actor.continue(
            State(
              ..state,
              recovery_waiters: Some([
                reply,
                ..option.unwrap(state.recovery_waiters, [])
              ]),
            ),
          )
      }
    }
    AwaitReady(reply) ->
      case state.phase {
        Ready(_, _) -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        Failed(reason) -> {
          process.send(reply, Error(reason))
          actor.continue(state)
        }
        Connecting(waiters) ->
          actor.continue(State(..state, phase: Connecting([reply, ..waiters])))
        // A reconnect can only start after we were Ready, i.e. after
        // await_ready already returned; treat as ready.
        Reconnecting(_) -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        SuspendedPendingTree(_, reason) -> {
          process.send(reply, Error(reason))
          actor.continue(state)
        }
      }

    DropChannel ->
      case state.phase {
        // Reuse the retryable-nack path: close the channel and enter the
        // reconnecting phase; the receiver's ChannelClosed drives the rejoin.
        Ready(core, _) -> actor.continue(reconnect_after_nack(state, core))
        Reconnecting(core) | SuspendedPendingTree(core, _) ->
          actor.continue(begin_reconnect(state, core))
        Connecting(_) | Failed(_) -> actor.continue(state)
      }

    Shutdown -> {
      let state =
        finish_recovery_waiters(state, Error("document runtime is closing"))
      let state = abort_outcome_waiters(state)
      let state = abort_pending_summary(state)
      let state = retire_ordinary_delivery(retire_transport_work(state))
      let _ = release_tree_transaction_caller(state)
      notify_tree_revertible_disposals(state.tree_revertible_disposals)
      case state.channel {
        Some(channel) -> channel.close()
        None -> Nil
      }
      actor.stop()
    }
  }
}

@target(erlang)
fn handle_create_live_tree(
  state: State,
  store: Option(String),
  stored: tree_schema.StoredSchema,
  initial: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
  reply: Subject(Result(#(String, tree_live.ViewToken), tree_error.Error)),
) -> actor.Next(State, Msg) {
  let created = {
    use core <- result.try(case state.phase, state.writable {
      Ready(core, None), True -> Ok(core)
      Failed(reason), _ -> Error(tree_error.TransportFailed(reason))
      _, _ -> Error(tree_error.NotReady)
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
    runtime_core.create_live_tree(
      core,
      store,
      id.uuid_v4(),
      stored,
      initial,
      view,
    )
  }
  case created {
    Error(error) -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(#(core, address, token, events)) -> {
      let state = fan_out(State(..state, phase: Ready(core, None)), events)
      process.send(reply, Ok(#(address, token)))
      actor.continue(state)
    }
  }
}

@target(erlang)
fn handle_live_tree_request(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  request: tree_live.Request,
  reply: Subject(Result(tree_live.Response, tree_error.Error)),
) -> actor.Next(State, Msg) {
  let writes = tree_live.writes(request)
  let prepared = {
    use _ <- result.try(
      transaction_tree_access(state, address, reply)
      |> result.map_error(tree_error.TransactionConflict),
    )
    use caller <- result.try(
      process.subject_owner(reply)
      |> result.map_error(fn(_) {
        tree_error.TransactionConflict("The transaction caller is unavailable")
      }),
    )
    use #(core, install, writable) <- result.try(case state.phase {
      Ready(core, marker) -> Ok(#(core, Ready(_, marker), marker == None))
      Reconnecting(core) -> Ok(#(core, Reconnecting, False))
      SuspendedPendingTree(core, reason) ->
        Ok(#(core, SuspendedPendingTree(_, reason), False))
      Connecting(_) -> Error(tree_error.NotReady)
      Failed(reason) -> Error(tree_error.TransportFailed(reason))
    })
    use _ <- result.try(case writes && !writable && !live_tree_abort(request) {
      True -> Error(tree_error.NotReady)
      False -> Ok(Nil)
    })
    let core = case core.live_namespace {
      None -> runtime_core.Core(..core, live_namespace: Some(id.uuid_v4()))
      Some(_) -> core
    }
    use transition <- result.try(runtime_core.live_request(
      core,
      address,
      selector,
      view,
      request,
    ))
    Ok(#(install, transition, caller))
  }
  case prepared {
    Error(error) -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(#(install, #(core, response, events, outbound), caller)) -> {
      let subscribers = case request {
        tree_live.Close(token) ->
          list.filter(state.tree_commit_subscribers, fn(subscriber) {
            subscriber.typed_view != Some(token)
          })
        _ -> state.tree_commit_subscribers
      }
      let next =
        State(
          ..state,
          phase: install(core),
          tree_commit_subscribers: subscribers,
        )
      let next = case request, next.active_tree_transaction {
        tree_live.Begin(_, _), None ->
          State(
            ..next,
            active_tree_transaction: Some(ActiveTreeTransaction(
              address,
              selector,
              caller,
              process.monitor(caller),
            )),
          )
        _, _ -> next
      }
      let #(next, disposals) = case request {
        tree_live.Close(token) ->
          case tree_live.checkout(token) {
            tree_types.DocumentCheckout -> #(next, [])
            tree_types.LocalCheckout(_) -> #(
              cleanup_tree_scope(next, address, selector),
              [],
            )
          }
        tree_live.Merge(_, source, True) -> #(
          cleanup_tree_scope(next, address, tree_live.checkout(source)),
          [],
        )
        tree_live.DisposeRevertible(id) | tree_live.Revert(id, True) ->
          take_tree_revertible_disposals(next, address, selector, id)
        _ -> #(next, [])
      }
      let #(next, outcome) = case writes {
        True -> queue_or_send(next, core, None, outbound)
        False -> #(next, Ok(Nil))
      }
      let outcome = case next.phase, outcome {
        Reconnecting(_), _ | _, Ok(Nil) -> Ok(response)
        _, Error(reason) -> Error(tree_error.TransportFailed(reason))
      }
      notify_tree_revertible_disposals(disposals)
      let next = fan_out_scoped(next, events)
      case request {
        tree_live.Commit(_) | tree_live.Abort(_) ->
          case next.active_tree_commit_delivery {
            Some(_) -> {
              process.send(
                next.self,
                FinishLiveTreeTransaction(core, outcome, reply),
              )
              actor.continue(next)
            }
            None -> finish_live_tree_transaction(next, core, outcome, reply)
          }
        _ -> {
          process.send(reply, outcome)
          actor.continue(next)
        }
      }
    }
  }
}

@target(erlang)
fn live_tree_abort(request: tree_live.Request) -> Bool {
  case request {
    tree_live.Abort(_) -> True
    _ -> False
  }
}

@target(erlang)
fn finish_live_tree_transaction(
  state: State,
  core: runtime_core.Core,
  outcome: Result(tree_live.Response, tree_error.Error),
  reply: Subject(Result(tree_live.Response, tree_error.Error)),
) -> actor.Next(State, Msg) {
  let state = finish_tree_transaction_caller(state, core)
  let #(state, drain_outcome) = case outcome {
    Ok(_) -> finish_tree_transaction_in_phase(state)
    Error(_) -> #(discard_deferred_operations(state), Ok(Nil))
  }
  process.send(reply, case outcome, drain_outcome {
    Error(error), _ -> Error(error)
    Ok(_), Error(reason) -> Error(tree_error.TransportFailed(reason))
    Ok(response), Ok(Nil) -> Ok(response)
  })
  actor.continue(state)
}

@target(erlang)
fn handle_tree_transaction_begin(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  constraints: List(tree_types.FieldPath),
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, None) ->
      case transaction_caller(state, reply) {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(caller) ->
          case
            runtime_core.begin_tree_transaction_on(
              core,
              address,
              selector,
              view,
              constraints,
            )
          {
            Error(error) -> {
              process.send(reply, Error(string.inspect(error)))
              actor.continue(state)
            }
            Ok(core) -> {
              let state = State(..state, phase: Ready(core, None))
              let state = case state.active_tree_transaction {
                Some(_) -> state
                None ->
                  State(
                    ..state,
                    active_tree_transaction: Some(ActiveTreeTransaction(
                      address,
                      selector,
                      caller,
                      process.monitor(caller),
                    )),
                  )
              }
              process.send(reply, Ok(Nil))
              actor.continue(state)
            }
          }
      }
    Ready(_, Some(_)) | Connecting(_) | Reconnecting(_) | Failed(_) -> {
      process.send(
        reply,
        Error("tree transaction requires a ready document connection"),
      )
      actor.continue(state)
    }
    SuspendedPendingTree(_, reason) -> {
      process.send(reply, Error(reason))
      actor.continue(state)
    }
  }
}

@target(erlang)
fn handle_tree_transaction_commit(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  case transaction_caller(state, reply) {
    Error(error) -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(_) ->
      case state.phase {
        Ready(core, None) ->
          case
            runtime_core.commit_tree_transaction_on(core, address, selector)
          {
            Error(error) ->
              case
                runtime_core.abort_tree_transaction_on(core, address, selector)
              {
                Error(abort_error) -> {
                  let reason =
                    string.inspect(error)
                    <> "; transaction abort failed: "
                    <> string.inspect(abort_error)
                  process.send(reply, Error(reason))
                  actor.continue(fail_active_tree_transaction(
                    state,
                    core,
                    reason,
                  ))
                }
                Ok(#(core, _)) -> {
                  let state = State(..state, phase: Ready(core, None))
                  let #(state, drain_outcome) =
                    finish_tree_transaction(state, core)
                  process.send(reply, case drain_outcome {
                    Ok(Nil) -> Error(string.inspect(error))
                    Error(drain_error) ->
                      Error(
                        string.inspect(error)
                        <> "; deferred operation failed: "
                        <> drain_error,
                      )
                  })
                  actor.continue(state)
                }
              }
            Ok(#(core, events, outbound)) -> {
              let #(state, send_outcome) =
                queue_or_send(state, core, None, outbound)
              let state = fan_out_scoped(state, events)
              case state.active_tree_commit_delivery {
                Some(_) -> {
                  process.send(
                    state.self,
                    FinishTreeTransactionCommit(core, send_outcome, reply),
                  )
                  actor.continue(state)
                }
                None ->
                  finish_tree_transaction_commit(
                    state,
                    core,
                    send_outcome,
                    reply,
                  )
              }
            }
          }
        Ready(core, Some(_)) -> {
          let #(state, outcome) =
            abort_tree_transaction_in_phase(state, core, address)
          let #(state, finish_outcome) = finish_tree_transaction_in_phase(state)
          process.send(reply, case outcome, finish_outcome {
            Error(error), _ | _, Error(error) -> Error(error)
            Ok(Nil), Ok(Nil) ->
              Error("tree transaction requires a ready document connection")
          })
          actor.continue(state)
        }
        Reconnecting(core) -> {
          let #(state, outcome) =
            abort_tree_transaction_in_phase(state, core, address)
          let #(state, finish_outcome) = finish_tree_transaction_in_phase(state)
          process.send(reply, case outcome, finish_outcome {
            Error(error), _ | _, Error(error) -> Error(error)
            Ok(Nil), Ok(Nil) ->
              Error("tree transaction requires a ready document connection")
          })
          actor.continue(state)
        }
        SuspendedPendingTree(core, reason) -> {
          let #(state, outcome) =
            abort_tree_transaction_in_phase(state, core, address)
          process.send(reply, case outcome {
            Ok(Nil) -> Error(reason)
            Error(error) -> Error(error)
          })
          actor.continue(state)
        }
        Connecting(_) | Failed(_) -> {
          process.send(
            reply,
            Error("tree transaction requires a ready document connection"),
          )
          actor.continue(state)
        }
      }
  }
}

@target(erlang)
fn finish_tree_transaction_commit(
  state: State,
  core: runtime_core.Core,
  send_outcome: Result(Nil, String),
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  let #(state, outcome) = case send_outcome {
    Error(error) -> #(
      discard_deferred_operations(finish_tree_transaction_caller(state, core)),
      Error(error),
    )
    Ok(Nil) -> finish_tree_transaction(state, core)
  }
  process.send(reply, outcome)
  actor.continue(state)
}

@target(erlang)
fn handle_tree_transaction_abort(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  case transaction_caller(state, reply) {
    Error(error) -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(_) ->
      case state.phase {
        Ready(core, None) ->
          case runtime_core.abort_tree_transaction_on(core, address, selector) {
            Error(error) -> {
              let reason = string.inspect(error)
              process.send(reply, Error(reason))
              actor.continue(fail_active_tree_transaction(state, core, reason))
            }
            Ok(#(core, events)) -> {
              let state = State(..state, phase: Ready(core, None))
              let state = fan_out_scoped(state, events)
              let #(state, outcome) = finish_tree_transaction(state, core)
              process.send(reply, outcome)
              actor.continue(state)
            }
          }
        Ready(core, Some(_))
        | Reconnecting(core)
        | SuspendedPendingTree(core, _) -> {
          let #(state, outcome) =
            abort_tree_transaction_in_phase(state, core, address)
          let #(state, finish_outcome) = finish_tree_transaction_in_phase(state)
          process.send(reply, case outcome, finish_outcome {
            Error(error), _ | _, Error(error) -> Error(error)
            Ok(Nil), Ok(Nil) -> Ok(Nil)
          })
          actor.continue(state)
        }
        Connecting(_) | Failed(_) -> {
          process.send(
            reply,
            Error("tree transaction requires a ready document connection"),
          )
          actor.continue(state)
        }
      }
  }
}

@target(erlang)
fn handle_monitored_process_down(
  state: State,
  down: process.Down,
) -> actor.Next(State, Msg) {
  case state.active_tree_commit_delivery, down {
    Some(active), process.ProcessDown(monitor, _, _)
      if monitor == active.monitor
    -> finish_tree_commit_delivery(state, active.event_id, Some(monitor))
    _, _ -> handle_tree_transaction_caller_down(state, down)
  }
}

@target(erlang)
fn handle_tree_transaction_caller_down(
  state: State,
  down: process.Down,
) -> actor.Next(State, Msg) {
  case state.active_tree_transaction, down {
    Some(active), process.ProcessDown(monitor, _, _)
      if monitor == active.monitor
    -> {
      case phase_core(state.phase) {
        None ->
          actor.continue(
            discard_deferred_operations(release_tree_transaction_caller(state)),
          )
        Some(core) ->
          case
            abort_all_tree_transactions(core, active.address, active.selector)
          {
            Error(error) ->
              actor.continue(fail(
                release_tree_transaction_caller(state),
                "tree transaction caller exit abort failed: "
                  <> string.inspect(error),
              ))
            Ok(core) -> {
              let state =
                install_phase_core(release_tree_transaction_caller(state), core)
              let #(state, _) = finish_tree_transaction_in_phase(state)
              actor.continue(state)
            }
          }
      }
    }
    _, _ -> actor.continue(state)
  }
}

@target(erlang)
fn transaction_caller(
  state: State,
  reply: Subject(Result(Nil, String)),
) -> Result(process.Pid, String) {
  use caller <- result.try(
    process.subject_owner(reply)
    |> result.map_error(fn(_) { "tree transaction caller is unavailable" }),
  )
  case state.active_tree_transaction {
    Some(active) if active.caller != caller ->
      Error("tree transaction uses another caller")
    Some(_) | None -> Ok(caller)
  }
}

@target(erlang)
fn tree_transaction_reply_is_owner(
  state: State,
  reply: Subject(Result(Nil, String)),
) -> Bool {
  case state.active_tree_transaction, process.subject_owner(reply) {
    Some(active), Ok(caller) -> active.caller == caller
    _, _ -> False
  }
}

@target(erlang)
fn finish_tree_transaction_in_phase(
  state: State,
) -> #(State, Result(Nil, String)) {
  case state.phase {
    Ready(core, _) ->
      case runtime_core.tree_transaction_depth(core) {
        0 -> drain_deferred_operations(state)
        _ -> #(state, Ok(Nil))
      }
    Reconnecting(core) ->
      case runtime_core.tree_transaction_depth(core), state.pending_reconnect {
        0, Some(connected) -> {
          let #(state, outcome) = adopt_reconnect_state(state, core, connected)
          case outcome {
            Error(error) -> #(state, Error(error))
            Ok(Nil) ->
              case state.phase {
                Ready(_, _) -> drain_deferred_operations(state)
                Connecting(_)
                | Reconnecting(_)
                | SuspendedPendingTree(_, _)
                | Failed(_) -> #(
                  state,
                  Error(
                    "reconnect did not become ready before operation replay",
                  ),
                )
              }
          }
        }
        0, None -> #(discard_deferred_operations(state), Ok(Nil))
        _, _ -> #(state, Ok(Nil))
      }
    Connecting(_) | SuspendedPendingTree(_, _) | Failed(_) -> #(
      discard_deferred_operations(state),
      Ok(Nil),
    )
  }
}

@target(erlang)
fn finish_tree_transaction(
  state: State,
  core: runtime_core.Core,
) -> #(State, Result(Nil, String)) {
  case runtime_core.tree_transaction_depth(core) {
    0 ->
      state
      |> finish_tree_transaction_caller(core)
      |> drain_deferred_operations
    _ -> #(state, Ok(Nil))
  }
}

@target(erlang)
fn finish_tree_transaction_caller(
  state: State,
  core: runtime_core.Core,
) -> State {
  case runtime_core.tree_transaction_depth(core) {
    0 -> release_tree_transaction_caller(state)
    _ -> state
  }
}

@target(erlang)
fn abort_tree_transaction_in_phase(
  state: State,
  core: runtime_core.Core,
  address: String,
) -> #(State, Result(Nil, String)) {
  let selector = case state.active_tree_transaction {
    Some(active) -> active.selector
    None -> tree_types.DocumentCheckout
  }
  case runtime_core.abort_tree_transaction_on(core, address, selector) {
    Error(error) -> {
      let reason = string.inspect(error)
      #(fail_active_tree_transaction(state, core, reason), Error(reason))
    }
    Ok(#(core, _)) -> {
      let state = install_phase_core(state, core)
      case runtime_core.tree_transaction_depth(core) {
        0 -> #(release_tree_transaction_caller(state), Ok(Nil))
        _ -> #(state, Ok(Nil))
      }
    }
  }
}

@target(erlang)
fn fail_active_tree_transaction(
  state: State,
  core: runtime_core.Core,
  reason: String,
) -> State {
  case runtime_core.tree_transaction_depth(core) > 0 {
    True -> fail(state, reason)
    False -> state
  }
}

@target(erlang)
fn abort_all_tree_transactions(
  core: runtime_core.Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(runtime_core.Core, runtime_core.CoreError) {
  case runtime_core.tree_transaction_depth(core) {
    0 -> Ok(core)
    _ -> {
      use #(core, _) <- result.try(runtime_core.abort_tree_transaction_on(
        core,
        address,
        selector,
      ))
      abort_all_tree_transactions(core, address, selector)
    }
  }
}

@target(erlang)
fn release_tree_transaction_caller(state: State) -> State {
  case state.active_tree_transaction {
    Some(active) -> process.demonitor_process(active.monitor)
    None -> Nil
  }
  State(..state, active_tree_transaction: None)
}

@target(erlang)
fn discard_deferred_operations(state: State) -> State {
  State(..state, deferred_operations: [])
}

@target(erlang)
fn phase_core(phase: Phase) -> Option(runtime_core.Core) {
  case phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      Some(core)
    Connecting(_) | Failed(_) -> None
  }
}

@target(erlang)
fn install_phase_core(state: State, core: runtime_core.Core) -> State {
  let phase = case state.phase {
    Ready(_, resubmit_at) -> Ready(core, resubmit_at)
    Reconnecting(_) -> Reconnecting(core)
    SuspendedPendingTree(_, reason) -> SuspendedPendingTree(core, reason)
    Connecting(waiters) -> Connecting(waiters)
    Failed(reason) -> Failed(reason)
  }

  State(..state, phase: phase)
}

@target(erlang)
fn cleanup_tree_scope(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> State {
  let #(retained_disposals, removed_disposals) =
    list.partition(state.tree_revertible_disposals, fn(disposal) {
      let revertible = disposal.revertible
      revertible.address != address || revertible.selector != selector
    })
  let state =
    State(
      ..state,
      subscribers: list.filter(state.subscribers, fn(subscriber) {
        subscriber.0 != address || subscriber.1 != selector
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
      tree_revertible_disposals: retained_disposals,
    )
  notify_tree_revertible_disposals(removed_disposals)
  state
}

@target(erlang)
/// Create a detached channel of the supplied type, and reply with the address
/// that the runtime generated. A detached channel is local state only, so this
/// function works in every phase that has a connection.
fn create_channel(
  state: State,
  reply: Subject(Result(String, String)),
  init: ChannelInit,
  verb: String,
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) -> {
      case new_detached(core, init) {
        Ok(#(core, address)) -> {
          process.send(reply, Ok(address))
          actor.continue(State(..state, phase: Ready(core, resubmit_at)))
        }
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
      }
    }
    Reconnecting(core) -> {
      case new_detached(core, init) {
        Ok(#(core, address)) -> {
          process.send(reply, Ok(address))
          actor.continue(State(..state, phase: Reconnecting(core)))
        }
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
      }
    }
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(
        reply,
        Error(verb <> " requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn new_detached(
  core: runtime_core.Core,
  init: ChannelInit,
) -> Result(#(runtime_core.Core, String), String) {
  use address <- result.try(
    runtime_core.new_channel_address(core, id.uuid_v4())
    |> result.map_error(string.inspect),
  )
  use core <- result.try(
    runtime_core.create_detached(core, address, init)
    |> result.map_error(string.inspect),
  )
  Ok(#(core, address))
}

@target(erlang)
fn try_set_alias_in_actor(
  state: State,
  store_id: String,
  alias: String,
  reply: Subject(Result(container.AliasResult, String)),
) -> actor.Next(State, Msg) {
  case lifecycle_caller(state, reply), state.phase, state.writable {
    Error(error), _, _ -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(_), Ready(core, resubmit_at), True ->
      case runtime_core.try_set_alias(core, store_id, alias) {
        Error(error) -> {
          process.send(reply, Error(string.inspect(error)))
          actor.continue(state)
        }
        Ok(#(_, _, Some(outcome))) -> {
          process.send(reply, Ok(outcome))
          actor.continue(state)
        }
        Ok(#(core, outbound, None)) -> {
          let key = #(store_id, alias)
          let state =
            State(
              ..state,
              alias_waiters: dict.insert(
                state.alias_waiters,
                key,
                list.append(
                  dict.get(state.alias_waiters, key) |> result.unwrap([]),
                  [reply],
                ),
              ),
            )
          let #(state, _) = queue_or_send(state, core, resubmit_at, outbound)
          actor.continue(state)
        }
      }
    Ok(_), Ready(_, _), False -> {
      process.send(
        reply,
        Error("try_set_alias requires a writable document connection"),
      )
      actor.continue(state)
    }
    Ok(_), _, _ -> {
      process.send(
        reply,
        Error("try_set_alias requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn create_data_store_in_actor(
  state: State,
  reply: Subject(Result(String, String)),
) -> actor.Next(State, Msg) {
  case lifecycle_caller(state, reply), state.phase, state.writable {
    Error(error), _, _ -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(_), Ready(core, resubmit_at), True -> {
      let store_id = id.uuid_v4()
      case runtime_core.create_detached_data_store(core, store_id) {
        Ok(core) -> {
          process.send(reply, Ok(store_id))
          actor.continue(State(..state, phase: Ready(core, resubmit_at)))
        }
        Error(error) -> {
          process.send(reply, Error(string.inspect(error)))
          actor.continue(state)
        }
      }
    }
    Ok(_), Ready(_, _), False -> {
      process.send(
        reply,
        Error("create_data_store requires a writable document connection"),
      )
      actor.continue(state)
    }
    Ok(_), _, _ -> {
      process.send(
        reply,
        Error("create_data_store requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn create_channel_in_actor(
  state: State,
  reply: Subject(Result(String, String)),
  store_id: String,
  init: ChannelInit,
  verb: String,
) -> actor.Next(State, Msg) {
  case lifecycle_caller(state, reply), state.phase, state.writable {
    Error(error), _, _ -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(_), Ready(core, resubmit_at), True -> {
      let created = {
        use address <- result.try(
          runtime_core.new_channel_address_in(core, store_id, id.uuid_v4())
          |> result.map_error(string.inspect),
        )
        use core <- result.try(
          runtime_core.create_detached(core, address, init)
          |> result.map_error(string.inspect),
        )
        Ok(#(core, address))
      }
      case created {
        Ok(#(core, address)) -> {
          process.send(reply, Ok(address))
          actor.continue(State(..state, phase: Ready(core, resubmit_at)))
        }
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
      }
    }
    Ok(_), Ready(_, _), False -> {
      process.send(
        reply,
        Error(verb <> " requires a writable document connection"),
      )
      actor.continue(state)
    }
    Ok(_), _, _ -> {
      process.send(
        reply,
        Error(verb <> " requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn create_tree_in_actor(
  state: State,
  reply: Subject(Result(String, String)),
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
  address: fn(runtime_core.Core) -> Result(String, runtime_core.CoreError),
  verb: String,
) -> actor.Next(State, Msg) {
  let compatible =
    tree_schema.can_view(stored, view) |> result.map_error(string.inspect)
  case lifecycle_caller(state, reply), compatible, state.phase, state.writable {
    Error(error), _, _, _ | _, Error(error), _, _ -> {
      process.send(reply, Error(error))
      actor.continue(state)
    }
    Ok(_), Ok(Nil), Ready(core, resubmit_at), True -> {
      let created = {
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
        Ok(#(core, address, events))
      }
      case created {
        Ok(#(core, address, events)) -> {
          process.send(reply, Ok(address))
          actor.continue(fan_out(
            State(..state, phase: Ready(core, resubmit_at)),
            events,
          ))
        }
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
      }
    }
    Ok(_), Ok(Nil), Ready(_, _), False -> {
      process.send(
        reply,
        Error(verb <> " requires a writable document connection"),
      )
      actor.continue(state)
    }
    Ok(_), Ok(Nil), _, _ -> {
      process.send(
        reply,
        Error(verb <> " requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn lifecycle_caller(
  state: State,
  reply: Subject(Result(value, String)),
) -> Result(Nil, String) {
  case state.active_tree_transaction {
    None -> Ok(Nil)
    Some(active) -> {
      use caller <- result.try(
        process.subject_owner(reply)
        |> result.map_error(fn(_) { "tree transaction caller is unavailable" }),
      )
      case caller == active.caller {
        True -> Ok(Nil)
        False -> Error("tree transaction uses another caller")
      }
    }
  }
}

@target(erlang)
fn resolve_sequence_crdt_address(
  state: State,
  address: String,
) -> Result(Nil, String) {
  case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      runtime_core.require_channel_type(core, address, SequenceCrdtChannel)
      |> result.map_error(string.inspect)
    Connecting(_) | Failed(_) ->
      Error("resolve_sequence_crdt requires a ready document connection")
  }
}

@target(erlang)
fn resolve_text_crdt_address(
  state: State,
  address: String,
) -> Result(Nil, String) {
  case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      runtime_core.require_channel_type(core, address, TextCrdtChannel)
      |> result.map_error(string.inspect)
    Connecting(_) | Failed(_) ->
      Error("resolve_text_crdt requires a ready document connection")
  }
}

@target(erlang)
fn handle_inbound(
  state: State,
  event: String,
  payload: Json,
) -> actor.Next(State, Msg) {
  case event {
    "connect_document_success" -> {
      use connected <- decode_or_suspend(
        state,
        payload,
        socket.connection_envelope_decoder(),
        "connect_document_success payload",
      )
      let connection = connected
      let connected = connection.handshake
      // Record what this connection negotiated before anything acts on it, and
      // on both paths — a reconnect may land on a different node with a
      // different answer.
      let state =
        State(
          ..state,
          supported_features: connected.supported_features,
          writable: connected.mode == WriteMode,
        )
      case state.phase {
        Connecting(_) -> {
          case state.seed, connected.summary_context {
            Some(_), _ | None, None ->
              finish_initial_connection(state, connection, None)
            None, Some(context) ->
              case fetch_summary(state, context) {
                Ok(summary) ->
                  finish_initial_connection(state, connection, Some(summary))
                Error(reason) ->
                  actor.continue(fail(state, "summary load failed: " <> reason))
              }
          }
        }
        Reconnecting(core) -> {
          case runtime_core.tree_transaction_depth(core) > 0 {
            True ->
              actor.continue(
                State(..state, pending_reconnect: Some(connection)),
              )
            False -> adopt_reconnect_connection(state, core, connection)
          }
        }
        // A late duplicate success; nothing to do.
        Ready(_, _) | SuspendedPendingTree(_, _) | Failed(_) ->
          actor.continue(state)
      }
    }

    "connect_document_error" ->
      case state.phase {
        SuspendedPendingTree(_, _) -> actor.continue(state)
        _ -> {
          use connect_error <- decode_or_suspend(
            state,
            payload,
            socket.connect_error_decoder(),
            "connect_document_error payload",
          )
          case
            connect_error.code >= 400
            && connect_error.code < 500
            && connect_error.code != 408
            && connect_error.code != 429
          {
            True ->
              actor.continue(suspend_or_fail(state, connect_error.message))
            False ->
              actor.continue(connection_failed(state, connect_error.message))
          }
        }
      }

    "op" -> {
      use message <- decode_or_suspend(
        state,
        payload,
        socket.operation_envelopes_decoder(),
        "op payload",
      )
      let #(state, _) = flush_outbound_now(state)
      case state.phase {
        Ready(core, _) ->
          case runtime_core.tree_transaction_depth(core) > 0 {
            True ->
              actor.continue(
                State(..state, deferred_operations: [
                  message.ops,
                  ..state.deferred_operations
                ]),
              )
            False -> {
              let #(state, _) = handle_operation_delivery(state, message.ops)
              actor.continue(state)
            }
          }
        Reconnecting(core) ->
          case
            state.pending_reconnect,
            runtime_core.tree_transaction_depth(core) > 0
          {
            Some(_), True ->
              actor.continue(
                State(..state, deferred_operations: [
                  message.ops,
                  ..state.deferred_operations
                ]),
              )
            _, _ -> actor.continue(state)
          }
        // Operations before/without an authoritative connected session carry
        // no state we can trust.
        Connecting(_) | SuspendedPendingTree(_, _) | Failed(_) ->
          actor.continue(state)
      }
    }

    "nack" -> {
      use nacks <- decode_or_suspend(
        state,
        payload,
        socket.nacks_decoder(),
        "nack payload",
      )
      case list.any(nacks, nack_is_fatal) {
        True ->
          actor.continue(suspend_or_fail(
            state,
            "fatal nack from server: " <> json.to_string(payload),
          ))
        False ->
          case state.phase {
            Ready(core, _) -> actor.continue(reconnect_after_nack(state, core))
            // Already tearing the channel down; the pending reconnect covers it.
            Connecting(_)
            | Reconnecting(_)
            | SuspendedPendingTree(_, _)
            | Failed(_) -> actor.continue(state)
          }
      }
    }

    // Ephemeral ripple broadcast: fan out to ripple subscribers. Malformed
    // payloads are dropped silently — ripples are best-effort.
    "signal" -> {
      case
        json.parse(json.to_string(payload), socket.ripple_message_decoder())
      {
        Error(_) -> Nil
        Ok(ripple) ->
          list.each(state.ripple_subscribers, fn(handler) { handler(ripple) })
      }
      actor.continue(state)
    }

    "presence_state" -> {
      notify_presence(state, PresenceState(payload))
      actor.continue(state)
    }

    "presence_diff" -> {
      notify_presence(state, PresenceDiff(payload))
      actor.continue(state)
    }

    "presence_error" -> {
      notify_presence(state, PresenceError(payload))
      actor.continue(state)
    }

    // Summary events, pongs: not part of the v1 surface.
    _ -> actor.continue(state)
  }
}

@target(erlang)
fn adopt_reconnect_connection(
  state: State,
  previous: runtime_core.Core,
  connection: wire.ConnectionEnvelope,
) -> actor.Next(State, Msg) {
  let #(state, _) = adopt_reconnect_state(state, previous, connection)
  actor.continue(state)
}

@target(erlang)
fn adopt_reconnect_state(
  state: State,
  previous: runtime_core.Core,
  connection: wire.ConnectionEnvelope,
) -> #(State, Result(Nil, String)) {
  let state = State(..state, pending_reconnect: None)
  let connected = connection.handshake
  case runtime_core.adopt_reconnect(previous, connected) {
    Error(error) -> {
      let reason = "reconnect failed: " <> string.inspect(error)
      #(fail(state, reason), Error(reason))
    }
    Ok(core) -> {
      let checkpoint = case connected.checkpoint_sequence_number {
        Some(checkpoint) -> checkpoint
        None ->
          connection.initial_messages
          |> list.last
          |> result.map(fn(envelope) { envelope.message.sequence_number })
          |> result.unwrap(core.last_seen_sequence_number)
      }
      let generation = state.generation
      let #(state, settle_outcome) =
        settle_reconnect_state(
          State(..state, phase: Reconnecting(core)),
          core,
          checkpoint,
        )
      case settle_outcome {
        Error(error) -> #(state, Error(error))
        Ok(Nil) -> {
          let #(state, initial_outcome) =
            handle_operation_delivery(state, connection.initial_messages)
          case initial_outcome {
            Error(error) -> #(state, Error(error))
            Ok(Nil) ->
              case state.phase {
                Ready(current, _)
                  if current.client_id == core.client_id
                  && state.generation == generation
                -> {
                  case runtime_core.reconnect_barrier_active(current) {
                    True -> {
                      let _ =
                        process.send_after(
                          state.self,
                          connect_timeout_milliseconds,
                          ReconnectTimedOut(current.client_id),
                        )
                      Nil
                    }
                    False -> Nil
                  }
                  let #(state, request_outcome) =
                    request_operations(
                      state,
                      runtime_core.catch_up_from(current, checkpoint),
                    )
                  case request_outcome {
                    Error(error) -> #(state, Error(error))
                    Ok(Nil) -> {
                      notify_presence_session(state, current)
                      #(state, Ok(Nil))
                    }
                  }
                }
                _ -> #(
                  state,
                  Error("reconnect state changed during handshake adoption"),
                )
              }
          }
        }
      }
    }
  }
}

@target(erlang)
fn drain_deferred_operations(state: State) -> #(State, Result(Nil, String)) {
  do_drain_deferred_operations(
    State(..state, deferred_operations: []),
    list.reverse(state.deferred_operations),
  )
}

@target(erlang)
fn do_drain_deferred_operations(
  state: State,
  deliveries: List(List(wire.SequencedEnvelope)),
) -> #(State, Result(Nil, String)) {
  case deliveries {
    [] -> #(state, Ok(Nil))
    [delivery, ..rest] ->
      case handle_operation_delivery(state, delivery) {
        #(state, Ok(Nil)) -> do_drain_deferred_operations(state, rest)
        #(state, Error(error)) -> #(state, Error(error))
      }
  }
}

@target(erlang)
fn handle_operation_delivery(
  state: State,
  operations: List(wire.SequencedEnvelope),
) -> #(State, Result(Nil, String)) {
  case state.phase {
    Ready(core, resubmit_at) ->
      case apply_operations(core, operations) {
        Error(runtime_core.UnsupportedJsonOtHistory(_, _, _) as error)
        | Error(
            runtime_core.ChannelBoundaryFailed(UnsupportedOtWindow(_)) as error,
          )
        | Error(runtime_core.UnsupportedJsonOtSubmission(_, _) as error) -> {
          let reason =
            "sequenced op processing failed: "
            <> string.inspect(error)
            <> "; preserve the checkpoint and history; request owner-approved recovery and a coordinated client update"
          let stopped = fail(discard_pending_outbound(state), reason)
          let stopped =
            State(
              ..stopped,
              phase: SuspendedPendingTree(core, reason),
              channel: None,
              generation: state.generation + 1,
            )
          case state.channel {
            Some(channel) -> channel.close()
            None -> Nil
          }
          #(stopped, Error(reason))
        }
        Error(error) -> {
          let reason =
            "sequenced op processing failed: " <> string.inspect(error)
          let state = case runtime_core.has_pending_tree(core) {
            True -> suspend_or_fail(state, reason)
            False -> fail(state, reason)
          }
          #(state, Error(reason))
        }
        Ok(#(core, events, resolutions, runtime_events, request_from, released)) -> {
          let state = resolve_claim_waiters(state, resolutions)
          let state = resolve_acquire_waiters(state, resolutions)
          let state = apply_runtime_events(state, runtime_events)
          let state =
            State(..state, phase: Ready(core, resubmit_at))
            |> fan_out_scoped(runtime_core.scope_tree_events(core, events))
          let #(state, request_outcome) =
            request_operations(state, request_from)
          case request_outcome {
            Error(reason) -> #(state, Error(reason))
            Ok(Nil) ->
              case state.phase, resubmit_at {
                // Mid-reconnect: the operations a kernel just released are
                // already in the in-flight queue, and `settle_reconnect` is
                // about to restamp that whole queue with fresh client sequence
                // numbers and send it. Sending them here as well would put two
                // copies of each on the wire.
                _, Some(checkpoint) ->
                  settle_reconnect_state(state, core, checkpoint)
                _, None -> {
                  let #(state, outcome) =
                    queue_or_send(state, core, None, released)
                  case state.phase {
                    Ready(_, _) -> #(arm_summary(state, core), outcome)
                    _ -> #(state, outcome)
                  }
                }
              }
          }
        }
      }
    Connecting(_) | Reconnecting(_) | SuspendedPendingTree(_, _) | Failed(_) -> #(
      state,
      Ok(Nil),
    )
  }
}

@target(erlang)
fn finish_initial_connection(
  state: State,
  connection: wire.ConnectionEnvelope,
  summary: Option(fluid_document.DocumentSummary),
) -> actor.Next(State, Msg) {
  let bootstrapped = case state.seed {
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
    Ok(bootstrapped) ->
      case complete_bootstrap(state, bootstrapped) {
        Ok(core) -> {
          notify_waiters(state.phase, Ok(Nil))
          notify_presence_session(state, core)
          actor.continue(State(..state, phase: Ready(core, None)))
        }
        Error(reason) -> actor.continue(fail(state, reason))
      }
    Error(core_error) ->
      actor.continue(fail(
        state,
        "bootstrap failed: " <> string.inspect(core_error),
      ))
  }
}

@target(erlang)
fn settle_reconnect_state(
  state: State,
  core: runtime_core.Core,
  checkpoint: Int,
) -> #(State, Result(Nil, String)) {
  case runtime_core.reconnect_ready(core, checkpoint) {
    True -> {
      case runtime_core.resubmit(runtime_core.go_live(core)) {
        Ok(#(core, outbound)) -> {
          let #(state, outcome) = queue_or_send(state, core, None, outbound)
          case state.phase, outcome {
            Ready(_, None), Ok(Nil) -> #(
              finish_recovery_waiters(state, Ok(Nil)),
              outcome,
            )
            _, _ -> #(state, outcome)
          }
        }
        Error(error) -> {
          let reason = string.inspect(error)
          let state = case runtime_core.has_pending_tree(core) {
            True -> suspend_or_fail(state, reason)
            False -> fail(state, reason)
          }
          #(state, Error(reason))
        }
      }
    }
    False -> #(State(..state, phase: Ready(core, Some(checkpoint))), Ok(Nil))
  }
}

@target(erlang)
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

@target(erlang)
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

@target(erlang)
fn apply_runtime_events(
  state: State,
  events: List(runtime_core.RuntimeEvent),
) -> State {
  list.fold(events, state, fn(state, event) {
    case state.pending_summary, event {
      _, runtime_core.AliasSettled(store_id, alias, outcome) -> {
        let key = #(store_id, alias)
        let waiters = dict.get(state.alias_waiters, key) |> result.unwrap([])
        list.each(waiters, fn(waiter) { process.send(waiter, Ok(outcome)) })
        State(..state, alias_waiters: dict.delete(state.alias_waiters, key))
      }
      Some(pending),
        runtime_core.SummaryProposalSequenced(
          Some(client_id),
          client_sequence_number,
          sequence_number,
        )
        if client_id == pending.client_id
        && client_sequence_number == pending.client_sequence_number
      ->
        State(
          ..state,
          pending_summary: Some(
            PendingSummary(
              ..pending,
              proposal_sequence_number: Some(sequence_number),
            ),
          ),
        )
      Some(pending), runtime_core.SummaryPublished(sequence_number, version_id)
        if pending.proposal_sequence_number == Some(sequence_number)
      -> resolve_pending_summary(state, Ok(version_id))
      Some(pending), runtime_core.SummaryRejected(sequence_number, reason)
        if pending.proposal_sequence_number == Some(sequence_number)
      -> resolve_pending_summary(state, Error(reason))
      _, _ -> state
    }
  })
}

@target(erlang)
fn resolve_pending_summary(
  state: State,
  outcome: Result(String, String),
) -> State {
  case state.pending_summary {
    None -> state
    Some(pending) -> {
      case pending.reply {
        Some(reply) -> process.send(reply, outcome)
        None -> Nil
      }
      State(..state, pending_summary: None)
    }
  }
}

@target(erlang)
fn handle_claim_submit(
  state: State,
  address: String,
  key: String,
  outcome: Subject(claims_kernel.ClaimOutcome),
  reply: Subject(ClaimSubmitReply),
  operate: fn(runtime_core.Core) ->
    Result(runtime_core.ClaimSubmitResult, runtime_core.CoreError),
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) ->
      case operate(core) {
        Error(runtime_core.WrongChannelType(..)) -> {
          process.send(reply, WrongChannelType)
          actor.continue(state)
        }
        // The core refused the claim for a reason that is not a channel type
        // mismatch. The actor reports the same refusal and stays alive: one
        // bad call must not take the whole document down.
        Error(_) -> {
          process.send(reply, WrongChannelType)
          actor.continue(state)
        }
        Ok(runtime_core.ClaimAlreadyClaimed(current_value)) -> {
          process.send(reply, AlreadyClaimed(current_value))
          actor.continue(state)
        }
        Ok(runtime_core.ClaimAlreadyPendingLocally) -> {
          process.send(reply, AlreadyPendingLocally)
          actor.continue(state)
        }
        Ok(runtime_core.ClaimPending(core, outbound, immediate_outcome)) -> {
          let state =
            register_claim_waiter(
              state,
              address,
              key,
              outcome,
              immediate_outcome,
            )
          let #(state, _) = queue_or_send(state, core, resubmit_at, outbound)
          process.send(reply, Pending(outcome))
          actor.continue(state)
        }
      }

    Reconnecting(core) ->
      case operate(core) {
        Error(runtime_core.WrongChannelType(..)) -> {
          process.send(reply, WrongChannelType)
          actor.continue(state)
        }
        // The core refused the claim for a reason that is not a channel type
        // mismatch. The actor reports the same refusal and stays alive: one
        // bad call must not take the whole document down.
        Error(_) -> {
          process.send(reply, WrongChannelType)
          actor.continue(state)
        }
        Ok(runtime_core.ClaimAlreadyClaimed(current_value)) -> {
          process.send(reply, AlreadyClaimed(current_value))
          actor.continue(state)
        }
        Ok(runtime_core.ClaimAlreadyPendingLocally) -> {
          process.send(reply, AlreadyPendingLocally)
          actor.continue(state)
        }
        Ok(runtime_core.ClaimPending(core, _outbound, immediate_outcome)) -> {
          process.send(reply, Pending(outcome))
          let state =
            register_claim_waiter(
              state,
              address,
              key,
              outcome,
              immediate_outcome,
            )
          actor.continue(State(..state, phase: Reconnecting(core)))
        }
      }

    // The connection is not ready yet. The actor refuses the claim instead
    // of a crash.
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(reply, WrongChannelType)
      actor.continue(state)
    }
  }
}

@target(erlang)
fn register_claim_waiter(
  state: State,
  address: String,
  key: String,
  waiter: Subject(claims_kernel.ClaimOutcome),
  immediate_outcome: Option(claims_kernel.ClaimOutcome),
) -> State {
  case immediate_outcome {
    Some(outcome) -> {
      process.send(waiter, outcome)
      state
    }
    None ->
      State(
        ..state,
        claim_waiters: dict.insert(state.claim_waiters, #(address, key), waiter),
      )
  }
}

@target(erlang)
fn resolve_claim_waiters(
  state: State,
  resolutions: List(#(String, Resolution)),
) -> State {
  let claim_waiters =
    list.fold(resolutions, state.claim_waiters, fn(acc, item) {
      let #(address, resolution) = item
      case resolution {
        ClaimResolved(key, outcome) ->
          case dict.get(acc, #(address, key)) {
            Ok(waiter) -> {
              process.send(waiter, outcome)
              dict.delete(acc, #(address, key))
            }
            Error(_) -> acc
          }
        AcquireResolved(_, _) -> acc
      }
    })
  State(..state, claim_waiters: claim_waiters)
}

@target(erlang)
fn abort_pending_summary(state: State) -> State {
  let state = case state.summary_upload {
    None -> state
    Some(upload) -> {
      beam_work.cancel(upload.work)
      case upload.reply {
        Some(reply) ->
          process.send(reply, Error("summary publication was interrupted"))
        None -> Nil
      }
      State(..state, summary_upload: None)
    }
  }
  resolve_pending_summary(state, Error("summary publication was interrupted"))
}

@target(erlang)
fn abort_outcome_waiters(state: State) -> State {
  dict.values(state.alias_waiters)
  |> list.flatten
  |> list.each(fn(waiter) {
    process.send(waiter, Error("datastore alias claim was interrupted"))
  })
  dict.values(state.claim_waiters)
  |> list.each(fn(waiter) { process.send(waiter, claims_kernel.Aborted) })
  dict.values(state.acquire_waiters)
  |> list.each(fn(waiter) {
    process.send(waiter, fifo_work_queue_kernel.Aborted)
  })
  State(
    ..state,
    claim_waiters: dict.new(),
    acquire_waiters: dict.new(),
    alias_waiters: dict.new(),
  )
}

@target(erlang)
/// Create an acquire id, submit the `Acquire` operation, and reply with that
/// id, so that the caller can complete or release the job later. The acquired
/// item arrives in the sequenced `Acquired` event, because the queue is not
/// optimistic.
fn handle_fifo_work_queue_acquire(
  state: State,
  address: String,
  reply: Subject(String),
) -> actor.Next(State, Msg) {
  let acquire_id = id.uuid_v4()
  process.send(reply, acquire_id)
  edit(state, fn(core) {
    runtime_core.fifo_work_queue_acquire(core, address, acquire_id)
  })
}

@target(erlang)
/// The same as `handle_fifo_work_queue_acquire`, and the function also registers
/// `outcome` to receive the consensus result of the acquire. That result
/// arrives immediately for a detached channel, in the `AcquireResolved`
/// resolution when the operation sequences, or as `Aborted` when the document
/// closes while the acquire is still in flight.
fn handle_fifo_work_queue_acquire_with_outcome(
  state: State,
  address: String,
  outcome: Subject(fifo_work_queue_kernel.AcquireOutcome),
  reply: Subject(String),
) -> actor.Next(State, Msg) {
  let acquire_id = id.uuid_v4()
  process.send(reply, acquire_id)
  case state.phase {
    Ready(core, resubmit_at) ->
      case
        runtime_core.fifo_work_queue_acquire_submit(core, address, acquire_id)
      {
        // The core refused the acquire, for example because the address
        // names another kernel. The actor resolves the waiter at once and
        // stays alive.
        Error(_) -> {
          process.send(outcome, fifo_work_queue_kernel.Aborted)
          actor.continue(state)
        }
        Ok(#(core, events, outbound, immediate_outcome)) -> {
          let state =
            register_acquire_waiter(
              state,
              address,
              acquire_id,
              outcome,
              immediate_outcome,
            )
          let #(state, _) = queue_or_send(state, core, resubmit_at, outbound)
          actor.continue(fan_out(state, events))
        }
      }
    Reconnecting(core) ->
      case
        runtime_core.fifo_work_queue_acquire_submit(core, address, acquire_id)
      {
        // The core refused the acquire, for example because the address
        // names another kernel. The actor resolves the waiter at once and
        // stays alive.
        Error(_) -> {
          process.send(outcome, fifo_work_queue_kernel.Aborted)
          actor.continue(state)
        }
        Ok(#(core, events, _outbound, immediate_outcome)) -> {
          let state =
            register_acquire_waiter(
              state,
              address,
              acquire_id,
              outcome,
              immediate_outcome,
            )
          actor.continue(fan_out(
            State(..state, phase: Reconnecting(core)),
            events,
          ))
        }
      }
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(outcome, fifo_work_queue_kernel.Aborted)
      actor.continue(state)
    }
  }
}

@target(erlang)
fn register_acquire_waiter(
  state: State,
  address: String,
  acquire_id: String,
  waiter: Subject(fifo_work_queue_kernel.AcquireOutcome),
  immediate_outcome: Option(fifo_work_queue_kernel.AcquireOutcome),
) -> State {
  case immediate_outcome {
    Some(outcome) -> {
      process.send(waiter, outcome)
      state
    }
    None ->
      State(
        ..state,
        acquire_waiters: dict.insert(
          state.acquire_waiters,
          #(address, acquire_id),
          waiter,
        ),
      )
  }
}

@target(erlang)
fn resolve_acquire_waiters(
  state: State,
  resolutions: List(#(String, Resolution)),
) -> State {
  let acquire_waiters =
    list.fold(resolutions, state.acquire_waiters, fn(acc, item) {
      let #(address, resolution) = item
      case resolution {
        AcquireResolved(acquire_id, outcome) ->
          case dict.get(acc, #(address, acquire_id)) {
            Ok(waiter) -> {
              process.send(waiter, outcome)
              dict.delete(acc, #(address, acquire_id))
            }
            Error(_) -> acc
          }
        ClaimResolved(_, _) -> acc
      }
    })
  State(..state, acquire_waiters: acquire_waiters)
}

@target(erlang)
fn handle_task_volunteer(
  state: State,
  address: String,
  task_id: String,
  reply: Subject(task_manager_kernel.VolunteerOutcome),
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) ->
      case runtime_core.task_manager_volunteer(core, address, task_id) {
        // The core refused the volunteer, for example because the address
        // names another kernel. The actor reports no assignment and stays
        // alive.
        Error(_) -> {
          process.send(reply, task_manager_kernel.DisconnectedBeforeAssignment)
          actor.continue(state)
        }
        Ok(#(core, events, outbound, outcome)) -> {
          let #(state, sent) = queue_or_send(state, core, resubmit_at, outbound)
          process.send(reply, case sent {
            Ok(Nil) -> outcome
            Error(_) -> task_manager_kernel.DisconnectedBeforeAssignment
          })
          actor.continue(fan_out(state, events))
        }
      }
    Reconnecting(core) ->
      case runtime_core.task_manager_volunteer(core, address, task_id) {
        // The core refused the volunteer, for example because the address
        // names another kernel. The actor reports no assignment and stays
        // alive.
        Error(_) -> {
          process.send(reply, task_manager_kernel.DisconnectedBeforeAssignment)
          actor.continue(state)
        }
        Ok(#(core, events, _outbound, outcome)) -> {
          process.send(reply, outcome)
          actor.continue(fan_out(
            State(..state, phase: Reconnecting(core)),
            events,
          ))
        }
      }
    // The connection is not ready yet, so no assignment can happen.
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(reply, task_manager_kernel.DisconnectedBeforeAssignment)
      actor.continue(state)
    }
  }
}

@target(erlang)
fn handle_task_complete(
  state: State,
  address: String,
  task_id: String,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  edit_with_result(
    state,
    reply,
    fn(core) { runtime_core.task_manager_complete(core, address, task_id) },
    "complete_task",
  )
}

@target(erlang)
fn edit(
  state: State,
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) -> {
      case operate(core) {
        // The core refused the edit, for example because the address names
        // another kernel, or because the edit is out of bounds. The actor
        // drops the edit and stays alive.
        Error(_) -> actor.continue(state)
        Ok(#(core, events, outbound)) -> {
          // An attachment waits for the next actor command.
          // Other operations push immediately. Reconnect keeps both in-flight.
          let #(state, _) = queue_or_send(state, core, resubmit_at, outbound)
          actor.continue(fan_out(state, events))
        }
      }
    }
    Reconnecting(core) -> {
      case operate(core) {
        // The core refused the edit, for example because the address names
        // another kernel, or because the edit is out of bounds. The actor
        // drops the edit and stays alive.
        Error(_) -> actor.continue(state)
        Ok(#(core, events, _outbound)) -> {
          actor.continue(fan_out(
            State(..state, phase: Reconnecting(core)),
            events,
          ))
        }
      }
    }
    // Edits are only reachable through handles returned after await_ready,
    // so this is either a race with a failure or API misuse. The actor drops
    // the edit and stays alive.
    Connecting(_) | SuspendedPendingTree(_, _) | Failed(_) ->
      actor.continue(state)
  }
}

@target(erlang)
fn edit_sequence_crdt_with_result(
  state: State,
  reply: Subject(Result(Nil, String)),
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
  verb: String,
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) ->
      case operate(core) {
        Ok(#(core, events, outbound)) -> {
          let #(state, outcome) =
            queue_or_send(state, core, resubmit_at, outbound)
          process.send(reply, outcome)
          actor.continue(fan_out(state, events))
        }
        Error(runtime_core.SequenceCrdtOperationFailed(_, detail)) -> {
          process.send(reply, Error(detail))
          actor.continue(state)
        }
        Error(error) -> {
          process.send(
            reply,
            Error(verb <> " failed: " <> string.inspect(error)),
          )
          actor.continue(state)
        }
      }
    Reconnecting(core) ->
      case operate(core) {
        Ok(#(core, events, _outbound)) -> {
          process.send(reply, Ok(Nil))
          actor.continue(fan_out(
            State(..state, phase: Reconnecting(core)),
            events,
          ))
        }
        Error(runtime_core.SequenceCrdtOperationFailed(_, detail)) -> {
          process.send(reply, Error(detail))
          actor.continue(state)
        }
        Error(error) -> {
          process.send(
            reply,
            Error(verb <> " failed: " <> string.inspect(error)),
          )
          actor.continue(state)
        }
      }
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(
        reply,
        Error(verb <> " before the document connection is ready"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn edit_text_crdt_with_result(
  state: State,
  reply: Subject(Result(Nil, String)),
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
  verb: String,
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) ->
      case operate(core) {
        Ok(#(core, events, outbound)) -> {
          let #(state, outcome) =
            queue_or_send(state, core, resubmit_at, outbound)
          process.send(reply, outcome)
          actor.continue(fan_out(state, events))
        }
        Error(runtime_core.TextCrdtOperationFailed(_, detail)) -> {
          process.send(reply, Error(detail))
          actor.continue(state)
        }
        Error(error) -> {
          process.send(
            reply,
            Error(verb <> " failed: " <> string.inspect(error)),
          )
          actor.continue(state)
        }
      }
    Reconnecting(core) ->
      case operate(core) {
        Ok(#(core, events, _outbound)) -> {
          process.send(reply, Ok(Nil))
          actor.continue(fan_out(
            State(..state, phase: Reconnecting(core)),
            events,
          ))
        }
        Error(runtime_core.TextCrdtOperationFailed(_, detail)) -> {
          process.send(reply, Error(detail))
          actor.continue(state)
        }
        Error(error) -> {
          process.send(
            reply,
            Error(verb <> " failed: " <> string.inspect(error)),
          )
          actor.continue(state)
        }
      }
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(
        reply,
        Error(verb <> " before the document connection is ready"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn edit_with_result(
  state: State,
  reply: Subject(Result(Nil, String)),
  operate: fn(runtime_core.Core) ->
    Result(
      #(
        runtime_core.Core,
        List(#(String, ChannelEvent)),
        List(wire.OutboundOperation),
      ),
      runtime_core.CoreError,
    ),
  verb: String,
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, resubmit_at) -> {
      case operate(core) {
        Error(runtime_core.TaskNotAssigned(_, task_id)) -> {
          process.send(reply, Error("task is not assigned: " <> task_id))
          actor.continue(state)
        }
        Error(core_error) -> {
          process.send(
            reply,
            Error(verb <> " failed: " <> string.inspect(core_error)),
          )
          actor.continue(state)
        }
        Ok(#(core, events, outbound)) -> {
          let #(state, outcome) =
            queue_or_send(state, core, resubmit_at, outbound)
          process.send(reply, outcome)
          actor.continue(fan_out(state, events))
        }
      }
    }
    Reconnecting(core) -> {
      case operate(core) {
        Error(runtime_core.TaskNotAssigned(_, task_id)) -> {
          process.send(reply, Error("task is not assigned: " <> task_id))
          actor.continue(state)
        }
        Error(core_error) -> {
          process.send(
            reply,
            Error(verb <> " failed: " <> string.inspect(core_error)),
          )
          actor.continue(state)
        }
        Ok(#(core, events, _outbound)) -> {
          process.send(reply, Ok(Nil))
          actor.continue(fan_out(
            State(..state, phase: Reconnecting(core)),
            events,
          ))
        }
      }
    }
    Connecting(_) | Failed(_) | SuspendedPendingTree(_, _) -> {
      process.send(
        reply,
        Error(verb <> " requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn read(state: State, default: t, extract: fn(runtime_core.Core) -> t) -> t {
  case state.phase {
    Ready(core, _) -> extract(core)
    Reconnecting(core) | SuspendedPendingTree(core, _) -> extract(core)
    Connecting(_) | Failed(_) -> default
  }
}

@target(erlang)
fn read_transaction_tree(
  state: State,
  address: String,
  reply: Subject(Result(a, String)),
  default: Result(a, String),
  extract: fn(runtime_core.Core) -> Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(transaction_tree_access(state, address, reply))
  read(state, default, extract)
}

@target(erlang)
fn transaction_tree_access(
  state: State,
  address: String,
  reply: Subject(a),
) -> Result(Nil, String) {
  case state.active_tree_transaction, phase_core(state.phase) {
    Some(active), Some(core) if active.address == address ->
      case core.active_tree_transaction {
        None -> Ok(Nil)
        Some(_) -> {
          use caller <- result.try(
            process.subject_owner(reply)
            |> result.map_error(fn(_) {
              "tree transaction caller is unavailable"
            }),
          )
          case caller == active.caller {
            True -> Ok(Nil)
            False -> Error("tree transaction uses another caller")
          }
        }
      }
    _, _ -> Ok(Nil)
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Reconnect helpers
// ─────────────────────────────────────────────────────────────────────────────

@target(erlang)
/// Enter the reconnecting phase after a channel closes. Drop the dead channel
/// and start a new receiver. That receiver does the handshake again, with the
/// last sequence number that this client saw.
fn begin_reconnect(state: State, core: runtime_core.Core) -> State {
  let state =
    discard_pending_outbound(state)
    |> retire_transport_work
    |> retire_ordinary_delivery
  let generation = state.generation + 1
  case state.channel {
    Some(channel) -> channel.close()
    None -> Nil
  }
  let work = connect_transport(state.transport, state.self, generation)
  notify_session_lost(state)
  let state = abort_pending_summary(state)
  State(
    ..state,
    channel: None,
    phase: Reconnecting(core),
    generation:,
    transport_work: Some(work),
    pending_reconnect: None,
    deferred_operations: [],
  )
}

@target(erlang)
fn connection_failed(state: State, reason: String) -> State {
  let state = discard_pending_outbound(state)
  case state.phase {
    Ready(core, _) | Reconnecting(core) ->
      case runtime_core.has_pending_tree(core) {
        True -> {
          let failures = state.reconnect_failures + 1
          case failures > 3 {
            True -> suspend_or_fail(state, reason)
            False -> {
              let state =
                retire_transport_work(state) |> retire_ordinary_delivery
              let generation = state.generation + 1
              let _ =
                process.send_after(
                  state.self,
                  failures * 100,
                  RetryReconnect(generation),
                )
              case state.channel {
                Some(channel) -> channel.close()
                None -> Nil
              }
              notify_session_lost(state)
              let state = abort_pending_summary(state)
              State(
                ..state,
                channel: None,
                phase: Reconnecting(core),
                generation: generation,
                reconnect_failures: failures,
                reconnect_error: Some(reason),
                pending_reconnect: None,
                deferred_operations: [],
              )
            }
          }
        }
        False -> suspend_or_fail(state, reason)
      }
    SuspendedPendingTree(_, _) -> state
    Connecting(_) | Failed(_) -> suspend_or_fail(state, reason)
  }
}

@target(erlang)
fn suspend_or_fail(state: State, reason: String) -> State {
  let state = finish_recovery_waiters(state, Error(reason))
  let state =
    discard_pending_outbound(state)
    |> retire_transport_work
    |> retire_ordinary_delivery
  case state.phase {
    Ready(core, _) | Reconnecting(core) -> {
      let state = abort_pending_summary(abort_outcome_waiters(state))
      case state.channel {
        Some(channel) -> channel.close()
        None -> Nil
      }
      notify_session_lost(state)
      State(
        ..state,
        channel: None,
        phase: SuspendedPendingTree(core, reason),
        generation: state.generation + 1,
        reconnect_error: Some(reason),
        pending_reconnect: None,
        deferred_operations: [],
      )
    }
    SuspendedPendingTree(_, _) -> state
    Connecting(_) | Failed(_) -> {
      case state.channel {
        Some(channel) -> channel.close()
        None -> Nil
      }
      fail(
        State(..state, channel: None, generation: state.generation + 1),
        reason,
      )
    }
  }
}

@target(erlang)
/// A nack that permits a retry. Retire the old receiver and start one new
/// connection generation.
fn reconnect_after_nack(state: State, core: runtime_core.Core) -> State {
  let state =
    discard_pending_outbound(state)
    |> retire_transport_work
    |> retire_ordinary_delivery
  let generation = state.generation + 1
  let work = connect_transport(state.transport, state.self, generation)
  case state.channel {
    Some(channel) -> channel.close()
    None -> Nil
  }
  notify_session_lost(state)
  let state = abort_pending_summary(state)
  State(
    ..state,
    channel: None,
    phase: Reconnecting(core),
    generation:,
    transport_work: Some(work),
    pending_reconnect: None,
    deferred_operations: [],
  )
}

@target(erlang)
fn nack_is_fatal(item: Nack(Dynamic)) -> Bool {
  case item.content.error_type {
    nack.InvalidScopeError -> True
    nack.LimitExceededError -> True
    nack.ThrottlingError | nack.BadRequestError -> item.content.code == 413
  }
}

@target(erlang)
fn request_operations(
  state: State,
  request_from: Option(Int),
) -> #(State, Result(Nil, String)) {
  case state.channel, request_from {
    Some(channel), Some(from) ->
      case
        channel.push("requestOps", socket.encode_request_operations(from: from))
      {
        Ok(Nil) -> #(state, Ok(Nil))
        Error(reason) -> #(connection_failed(state, reason), Error(reason))
      }
    _, _ -> #(state, Ok(Nil))
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Summaries
// ─────────────────────────────────────────────────────────────────────────────

@target(erlang)
/// Schedule an attempt to summarize, if the policy asks for one and no attempt
/// is pending.
///
/// The delay keeps the cost of a room low. Every client crosses the threshold
/// on the same operation. Each client then waits for a different interval,
/// which comes from its id. The first published summary advances
/// `last_summary_sequence_number` on every client. The rest of the room checks
/// again in `MaybeSummarize` and stops. A lost race costs one
/// unnecessary upload, and nothing more.
fn arm_summary(state: State, core: runtime_core.Core) -> State {
  case runtime_core.has_tree(core) {
    True -> state
    False -> arm_native_summary(state, core)
  }
}

@target(erlang)
fn arm_native_summary(state: State, core: runtime_core.Core) -> State {
  case state.auto_summary, state.summary_armed, state.pending_summary {
    Some(policy), False, None ->
      case runtime_core.wants_summary(core, policy) {
        False -> state
        True -> {
          let _ =
            process.send_after(
              state.self,
              runtime_core.summary_jitter_milliseconds(core, policy),
              MaybeSummarize,
            )
          State(..state, summary_armed: True)
        }
      }
    _, _, _ -> state
  }
}

@target(erlang)
fn handle_summarize(
  state: State,
  reply: Subject(Result(String, String)),
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, _) | Reconnecting(core) | SuspendedPendingTree(core, _) ->
      case runtime_core.has_tree(core) && core.persistence == None {
        True -> {
          process.send(
            reply,
            Error("tree summary publication is not supported"),
          )
          actor.continue(state)
        }
        False -> handle_native_summarize(state, reply)
      }
    Connecting(_) | Failed(_) -> handle_native_summarize(state, reply)
  }
}

@target(erlang)
fn handle_native_summarize(
  state: State,
  reply: Subject(Result(String, String)),
) -> actor.Next(State, Msg) {
  // Summarizing is only well-defined while fully synced with a live channel:
  // the confirmed state is stable and the summarize operation can go out
  // immediately.
  case state.phase, state.channel, state.pending_summary {
    Ready(core, None), Some(_), None ->
      case do_summarize(state, core, Some(reply)) {
        Ok(state) -> actor.continue(state)
        Error(#(core, reason)) -> {
          process.send(reply, Error(reason))
          actor.continue(State(..state, phase: Ready(core, None)))
        }
      }
    Ready(_, None), Some(_), Some(_) -> {
      process.send(reply, Error("a summary publication is already pending"))
      actor.continue(state)
    }
    Ready(_, None), None, _
    | Ready(_, Some(_)), _, _
    | Connecting(_), _, _
    | Reconnecting(_), _, _
    | SuspendedPendingTree(_, _), _, _
    | Failed(_), _, _
    -> {
      process.send(
        reply,
        Error("summarize is only available once the connection is fully synced"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
/// Freeze the confirmed summary and upload it in an owned worker.
fn do_summarize(
  state: State,
  core: runtime_core.Core,
  reply: Option(Subject(Result(String, String))),
) -> Result(State, #(runtime_core.Core, String)) {
  use _ <- result.try(case state.summary_upload {
    None -> Ok(Nil)
    Some(_) -> Error(#(core, "a summary publication is already pending"))
  })
  use _ <- result.try(
    case runtime_core.has_tree(core) && core.persistence == None {
      True -> Error("tree summary publication is not supported")
      False -> Ok(Nil)
    }
    |> result.map_error(fn(error) { #(core, error) }),
  )
  use token <- result.try(
    option.to_result(
      state.connect_message.token,
      "summarize requires an auth token",
    )
    |> result.map_error(fn(error) { #(core, error) }),
  )
  use _ <- result.try(
    case runtime_core.is_synced(core) {
      True -> Ok(Nil)
      False ->
        Error(
          "summarize requires the client to be caught up; retry once "
          <> "in-flight edits have been acknowledged",
        )
    }
    |> result.map_error(fn(error) { #(core, error) }),
  )
  use #(core, captured) <- result.try(
    runtime_core.generate_summary(core)
    |> result.map_error(fn(error) { #(core, string.inspect(error)) }),
  )
  use hierarchy <- result.try(
    fluid_document.encode(captured)
    |> result.map_error(fn(error) { #(core, string.inspect(error)) }),
  )
  let attempt_id = state.next_summary_attempt_id
  let work =
    beam_work.start(process.self(), fn() {
      let outcome =
        git_storage.stage_hierarchy_owned(
          base_url: http_base_url(state),
          tenant: state.connect_message.tenant_id,
          token: token,
          tree: hierarchy,
        )
        |> result.map_error(git_storage.error_to_string)
      process.send(
        state.self,
        SummaryStored(state.generation, attempt_id, outcome),
      )
    })
  let _ =
    process.send_after(
      state.self,
      summary_timeout_milliseconds,
      SummaryTimedOut(attempt_id),
    )
  Ok(
    State(
      ..state,
      phase: Ready(core, None),
      summary_upload: Some(SummaryUpload(
        work,
        state.generation,
        attempt_id,
        fluid_document.sequence_number(captured),
        reply,
      )),
      next_summary_attempt_id: attempt_id + 1,
    ),
  )
}

@target(erlang)
fn finish_summary_upload(
  state: State,
  generation: Int,
  attempt_id: Int,
  outcome: Result(String, String),
) -> State {
  case state.summary_upload {
    Some(upload)
      if upload.generation == generation
      && generation == state.generation
      && upload.attempt_id == attempt_id
    -> {
      let #(state, flushed) = flush_outbound_now(state)
      case state.summary_upload, state.phase, outcome, flushed {
        Some(_), Ready(core, None), Ok(tree_sha), Ok(Nil) -> {
          let #(core, outbound) =
            runtime_core.build_summarize(
              core,
              tree_sha,
              "watershed summary",
              upload.reference_sequence_number,
            )
          let pending =
            PendingSummary(
              tree_id: tree_sha,
              client_id: core.client_id,
              client_sequence_number: outbound.client_sequence_number,
              proposal_sequence_number: None,
              attempt_id: attempt_id,
              reply: upload.reply,
            )
          let state =
            State(..state, summary_upload: None, pending_summary: Some(pending))
          send_ready(state, core, None, [outbound]).0
        }
        Some(_), _, Error(reason), _ -> {
          case upload.reply {
            Some(reply) -> process.send(reply, Error(reason))
            None -> beam_work.report_summary_failure(reason)
          }
          State(..state, summary_upload: None)
        }
        Some(_), _, _, _ -> abort_pending_summary(state)
        None, _, _, _ -> state
      }
    }
    _ -> state
  }
}

@target(erlang)
/// Close the gap between the seed point of the bootstrap and the earliest
/// operation that the server pushed in band. The function reads the missing
/// prefix from the deltas REST endpoint, one page at a time, until the history
/// has no gap. A bootstrap must not complete on a history with a gap, so every
/// failure here is fatal.
fn complete_bootstrap(
  state: State,
  bootstrapped: runtime_core.Bootstrapped,
) -> Result(runtime_core.Core, String) {
  case bootstrapped {
    runtime_core.Complete(core) -> Ok(core)
    runtime_core.MissingPrefix(core, checkpoint, from, to) -> {
      use deltas <- result.try(
        fetch_missing_deltas(state, from, to)
        |> result.map_error(fn(reason) { "history catch-up failed: " <> reason }),
      )
      case
        runtime_core.resume_bootstrap_envelopes(
          core,
          checkpoint: checkpoint,
          deltas: deltas,
        )
      {
        Ok(next) -> complete_bootstrap(state, next)
        Error(core_error) ->
          Error("bootstrap failed: " <> string.inspect(core_error))
      }
    }
  }
}

@target(erlang)
fn fetch_missing_deltas(
  state: State,
  from: Int,
  to: Int,
) -> Result(List(wire.SequencedEnvelope), String) {
  case state.connect_message.token {
    None -> Error("history catch-up requires an auth token")
    Some(token) ->
      git_storage.fetch_enveloped_deltas(
        base_url: http_base_url(state),
        tenant: state.connect_message.tenant_id,
        token: token,
        document: state.connect_message.document_id,
        from: from,
        to: to,
      )
      |> result.map_error(git_storage.error_to_string)
  }
}

@target(erlang)
fn fetch_document_versions(
  state: State,
  count: Int,
) -> Result(List(git_storage.SummaryVersion), String) {
  case state.connect_message.token {
    None -> Error("listing versions requires an auth token")
    Some(token) ->
      git_storage.fetch_versions(
        base_url: http_base_url(state),
        tenant: state.connect_message.tenant_id,
        token: token,
        document: state.connect_message.document_id,
        count: count,
      )
      |> result.map_error(git_storage.error_to_string)
  }
}

@target(erlang)
fn fetch_version_blob(
  state: State,
  handle: String,
) -> Result(summary_blob.SummaryBlob, String) {
  case state.connect_message.token {
    None -> Error("loading a version requires an auth token")
    Some(token) -> {
      use tree <- result.try(
        git_storage.fetch_hierarchy(
          base_url: http_base_url(state),
          tenant: state.connect_message.tenant_id,
          token: token,
          commit_id: handle,
        )
        |> result.map_error(git_storage.error_to_string),
      )
      decode_document(tree) |> result.map(fluid_document.inspect)
    }
  }
}

@target(erlang)
fn fetch_summary(
  state: State,
  context: SummaryContext,
) -> Result(fluid_document.DocumentSummary, String) {
  case state.connect_message.token {
    None -> Error("loading a summarized document requires an auth token")
    Some(token) -> {
      use tree <- result.try(
        git_storage.fetch_hierarchy(
          base_url: http_base_url(state),
          tenant: state.connect_message.tenant_id,
          token: token,
          commit_id: context.handle,
        )
        |> result.map_error(git_storage.error_to_string),
      )
      decode_document(tree)
    }
  }
}

@target(erlang)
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

@target(erlang)
/// The base HTTP or HTTPS URL for the git-storage calls. It comes from the host
/// and the port of the socket. floodgate serves the Phoenix socket and the REST
/// API from the same origin.
fn http_base_url(state: State) -> String {
  "http://" <> state.host <> ":" <> int.to_string(state.port)
}

@target(erlang)
fn send_outbound_checked(
  channel: Option(TransportHandle),
  client_id: String,
  outbound: List(wire.OutboundOperation),
) -> Result(Nil, String) {
  case channel, outbound {
    _, [] -> Ok(Nil)
    Some(channel), _ ->
      list.try_fold(
        list.sized_chunk(outbound, max_operations_per_submission),
        Nil,
        fn(_, chunk) {
          channel.push(
            "submitOp",
            socket.encode_submit_operation(client_id, [
              chunk,
            ]),
          )
        },
      )
    None, _ -> Error("channel is unavailable")
  }
}

@target(erlang)
fn send_or_suspend(
  state: State,
  core: runtime_core.Core,
  outcome: Result(Nil, String),
) -> #(State, Result(Nil, String)) {
  case outcome {
    Ok(Nil) -> #(state, outcome)
    Error(reason) ->
      case runtime_core.has_pending_tree(core) {
        False -> #(suspend_or_fail(state, reason), outcome)
        True -> #(
          abort_outcome_waiters(connection_failed(state, reason)),
          outcome,
        )
      }
  }
}

@target(erlang)
fn queue_or_send(
  state: State,
  core: runtime_core.Core,
  resubmit_at: Option(Int),
  outbound: List(wire.OutboundOperation),
) -> #(State, Result(Nil, String)) {
  case
    resubmit_at,
    outbound,
    state.pending_outbound != []
    && !runtime_core.outbound_contexts_compatible(
      state.pending_outbound,
      outbound,
    )
  {
    _, [], _ -> #(State(..state, phase: Ready(core, resubmit_at)), Ok(Nil))
    Some(_), _, _ -> #(State(..state, phase: Ready(core, resubmit_at)), Ok(Nil))
    None, _, True -> {
      let #(state, outcome) =
        flush_outbound_now(State(..state, phase: Ready(core, None)))
      case outcome, state.phase {
        Error(_), _ -> #(state, outcome)
        Ok(Nil), Ready(current, None) ->
          queue_or_send(state, current, None, outbound)
        Ok(Nil), _ -> #(state, Ok(Nil))
      }
    }
    None, _, False -> {
      let defer =
        state.pending_outbound != []
        || runtime_core.outbound_has_attachment(outbound)
        |> result.unwrap(False)
      case defer {
        False -> send_ready(state, core, None, outbound)
        True -> {
          let arm = !state.outbound_flush_armed
          let state =
            State(
              ..state,
              phase: Ready(core, None),
              pending_outbound: list.append(state.pending_outbound, outbound),
              outbound_flush_armed: True,
            )
          case arm {
            False -> Nil
            True -> {
              let _ = process.send_after(state.self, 1, FlushOutbound)
              Nil
            }
          }
          #(state, Ok(Nil))
        }
      }
    }
  }
}

@target(erlang)
fn flush_outbound(state: State) -> actor.Next(State, Msg) {
  actor.continue(flush_outbound_now(state).0)
}

@target(erlang)
fn flush_outbound_now(state: State) -> #(State, Result(Nil, String)) {
  let pending = state.pending_outbound
  let state = State(..state, pending_outbound: [], outbound_flush_armed: False)
  case state.phase, pending {
    _, [] -> #(state, Ok(Nil))
    Ready(core, None), _ ->
      case runtime_core.coalesce_outbound_operations(core, pending) {
        Error(error) -> {
          let reason = string.inspect(error)
          #(State(..state, phase: Failed(reason)), Error(reason))
        }
        Ok(#(core, outbound)) -> {
          let #(state, outcome) =
            send_or_suspend(
              State(..state, phase: Ready(core, None)),
              core,
              send_outbound_checked(state.channel, core.client_id, outbound),
            )
          #(state, outcome)
        }
      }
    _, _ -> #(state, Ok(Nil))
  }
}

@target(erlang)
fn discard_pending_outbound(state: State) -> State {
  State(..state, pending_outbound: [], outbound_flush_armed: False)
}

@target(erlang)
fn send_ready(
  state: State,
  core: runtime_core.Core,
  resubmit_at: Option(Int),
  outbound: List(wire.OutboundOperation),
) -> #(State, Result(Nil, String)) {
  let state = State(..state, phase: Ready(core, resubmit_at))
  case resubmit_at, state.channel {
    None, Some(_) -> {
      let #(state, outcome) =
        send_or_suspend(
          state,
          core,
          send_outbound_checked(state.channel, core.client_id, outbound),
        )
      case outcome {
        Ok(Nil) -> #(
          State(..state, reconnect_failures: 0, reconnect_error: None),
          outcome,
        )
        Error(_) -> #(state, outcome)
      }
    }
    _, _ -> #(state, Ok(Nil))
  }
}

@target(erlang)
/// Route events in sequence. Ordinary callbacks run outside the actor.
/// Tree commit and change delivery retains its monitored ordering.
fn fan_out(state: State, events: List(#(String, ChannelEvent))) -> State {
  fan_out_scoped(
    state,
    list.map(events, fn(event) {
      #(event.0, tree_types.DocumentCheckout, event.1)
    }),
  )
}

@target(erlang)
fn fan_out_scoped(
  state: State,
  events: List(runtime_core.ScopedTreeEvent),
) -> State {
  fan_out_frozen(
    state,
    list.map(events, fn(event) { #(event, state.subscribers) }),
  )
}

@target(erlang)
fn fan_out_frozen(state: State, events: List(FrozenEvent)) -> State {
  case state.ordinary_delivery {
    Some(_) ->
      case events {
        [] -> state
        _ ->
          State(
            ..state,
            ordinary_events: OrdinaryEvents(..state.ordinary_events, back: [
              events,
              ..state.ordinary_events.back
            ]),
          )
      }
    None -> fan_out_tree_scoped(state, events)
  }
}

@target(erlang)
fn fan_out_tree_scoped(state: State, events: List(FrozenEvent)) -> State {
  case state.active_tree_commit_delivery {
    Some(active) ->
      State(
        ..state,
        active_tree_commit_delivery: Some(
          ActiveTreeCommitDelivery(
            ..active,
            remaining_events: list.append(
              active.remaining_events,
              list.map(events, fn(frozen) { frozen.0 }),
            ),
          ),
        ),
      )
    None ->
      case events {
        [] ->
          case state.ordinary_events {
            OrdinaryEvents([], []) -> state
            OrdinaryEvents([], back) ->
              fan_out_tree_scoped(
                State(
                  ..state,
                  ordinary_events: OrdinaryEvents(list.reverse(back), []),
                ),
                [],
              )
            OrdinaryEvents([batch, ..front], back) ->
              fan_out_tree_scoped(
                State(..state, ordinary_events: OrdinaryEvents(front, back)),
                batch,
              )
          }
        [#(#(address, selector, event), subscribers), ..rest] ->
          case event {
            TreeCommitApplied(revision, kind, local, revertible) ->
              start_tree_commit_delivery(
                state,
                address,
                selector,
                revision,
                kind,
                local,
                revertible,
                list.map(rest, fn(frozen) { frozen.0 }),
              )
            TreeCommitSettled(revision, outcome) ->
              fan_out_frozen(
                settle_tree_commit(state, address, selector, revision, outcome),
                rest,
              )
            _ -> {
              let matching =
                list.filter(subscribers, fn(subscriber) {
                  subscriber.0 == address && subscriber.1 == selector
                })
              case matching {
                [] ->
                  case event {
                    TreeEvent(change) ->
                      start_tree_change_delivery(
                        state,
                        address,
                        selector,
                        change,
                        list.map(rest, fn(frozen) { frozen.0 }),
                      )
                    _ -> fan_out_frozen(state, rest)
                  }
                _ -> {
                  let event_id = state.next_ordinary_event_id
                  let work =
                    beam_work.start(process.self(), fn() {
                      // The guardian advances delivery if the worker is killed.
                      use <- beam_work.with_cleanup(fn() {
                        process.send(
                          state.self,
                          OrdinaryDeliveryFinished(state.generation, event_id),
                        )
                      })
                      beam_work.notify(fn() {
                        list.each(matching, fn(subscriber) {
                          let live =
                            process.call(
                              state.self,
                              waiting: connect_timeout_milliseconds,
                              sending: fn(reply) {
                                OrdinaryScopeActive(
                                  state.generation,
                                  address,
                                  selector,
                                  subscriber.3,
                                  reply,
                                )
                              },
                            )
                          case live {
                            True ->
                              beam_work.notify(fn() { subscriber.2(event) })
                            False -> Nil
                          }
                        })
                      })
                    })
                  State(
                    ..state,
                    ordinary_delivery: Some(OrdinaryDelivery(
                      work,
                      event_id,
                      case event {
                        TreeEvent(change) -> Some(#(address, selector, change))
                        _ -> None
                      },
                      rest,
                    )),
                    next_ordinary_event_id: event_id + 1,
                  )
                }
              }
            }
          }
      }
  }
}

@target(erlang)
fn start_tree_commit_delivery(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  kind: tree_types.TreeCommitKind,
  local: Bool,
  revertible: Bool,
  remaining_events: List(runtime_core.ScopedTreeEvent),
) -> State {
  let subscribers =
    list.filter(state.tree_commit_subscribers, fn(subscriber) {
      subscriber.address == address
      && subscriber.selector == selector
      && case subscriber.handler {
        CommitHandler(_) -> True
        ChangeHandler(_) -> False
      }
    })
  case subscribers {
    [] -> fan_out_scoped(state, remaining_events)
    _ -> {
      let event_id = state.next_tree_commit_event_id
      let get_revertible = case local && revertible {
        True ->
          Some(fn() {
            call_runtime_with_errors(
              state.self,
              fn(reply) {
                RetainTreeRevertible(
                  address,
                  selector,
                  revision,
                  kind,
                  event_id,
                  reply,
                )
              },
              tree_error.ClosedRuntime,
              tree_error.RequestTimeout,
            )
            |> result.map(fn(id) {
              TreeRevertible(state.self, address, selector, id, revision)
            })
          })
        False -> None
      }
      let on_settled = case local {
        True ->
          Some(fn(handler) {
            call_runtime_with_errors(
              state.self,
              fn(reply) {
                RegisterTreeSettlement(
                  address,
                  selector,
                  revision,
                  event_id,
                  handler,
                  reply,
                )
              },
              tree_error.ClosedRuntime,
              tree_error.RequestTimeout,
            )
          })
        False -> None
      }
      let event = TreeCommitEvent(kind, local, get_revertible, on_settled)
      start_tree_delivery(
        state,
        address,
        selector,
        Some(revision),
        subscribers,
        fn(handler) {
          case handler {
            CommitHandler(callback) -> callback(event)
            ChangeHandler(_) -> Nil
          }
        },
        remaining_events,
      )
    }
  }
}

@target(erlang)
fn start_tree_change_delivery(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  event: tree_kernel.TreeEvent,
  remaining_events: List(runtime_core.ScopedTreeEvent),
) -> State {
  let subscribers =
    list.filter(state.tree_commit_subscribers, fn(subscriber) {
      subscriber.address == address
      && subscriber.selector == selector
      && case subscriber.handler {
        ChangeHandler(_) -> True
        CommitHandler(_) -> False
      }
    })
  start_tree_delivery(
    state,
    address,
    selector,
    None,
    subscribers,
    fn(handler) {
      case handler {
        ChangeHandler(callback) -> callback(event)
        CommitHandler(_) -> Nil
      }
    },
    remaining_events,
  )
}

@target(erlang)
fn start_tree_delivery(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: Option(fluid_ids.StableId),
  subscribers: List(TreeCommitSubscriber),
  notify: fn(TreeSubscriptionHandler) -> Nil,
  remaining_events: List(runtime_core.ScopedTreeEvent),
) -> State {
  case subscribers {
    [] -> fan_out_scoped(state, remaining_events)
    _ -> {
      let #(state, remaining_events) =
        take_ordinary_backlog(state, remaining_events)
      let event_id = state.next_tree_commit_event_id
      let delivery =
        process.spawn_unlinked(fn() {
          list.each(subscribers, fn(subscriber) {
            case
              process.call(
                state.self,
                waiting: connect_timeout_milliseconds,
                sending: fn(reply) {
                  TreeCommitSubscriberActive(
                    subscriber.id,
                    address,
                    selector,
                    reply,
                  )
                },
              )
            {
              True -> notify(subscriber.handler)
              False -> Nil
            }
          })
          process.send(state.self, CommitDeliveryFinished(event_id))
        })
      State(
        ..state,
        active_tree_commit_delivery: Some(ActiveTreeCommitDelivery(
          event_id,
          address,
          selector,
          revision,
          False,
          delivery,
          process.monitor(delivery),
          remaining_events,
        )),
        next_tree_commit_event_id: event_id + 1,
      )
    }
  }
}

@target(erlang)
fn take_ordinary_backlog(
  state: State,
  remaining_events: List(runtime_core.ScopedTreeEvent),
) -> #(State, List(runtime_core.ScopedTreeEvent)) {
  case state.ordinary_events {
    OrdinaryEvents([], []) -> #(state, remaining_events)
    OrdinaryEvents(front, back) -> {
      let queued =
        list.append(front, list.reverse(back))
        |> list.flatten
        |> list.map(fn(frozen) { frozen.0 })
      #(
        State(..state, ordinary_events: OrdinaryEvents([], [])),
        list.append(remaining_events, queued),
      )
    }
  }
}

@target(erlang)
fn handle_retain_tree_revertible(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  kind: tree_types.TreeCommitKind,
  event_id: Int,
  reply: Subject(Result(tree_types.RevertibleId, tree_error.Error)),
) -> actor.Next(State, Msg) {
  case state.active_tree_commit_delivery {
    Some(active)
      if active.event_id == event_id
      && active.address == address
      && active.selector == selector
      && active.revision == Some(revision)
      && !active.acquired
    ->
      case phase_core(state.phase) {
        None -> {
          process.send(reply, Error(tree_error.ClosedRuntime))
          actor.continue(state)
        }
        Some(core) ->
          case
            runtime_core.retain_tree_revertible_on(
              core,
              address,
              selector,
              revision,
              kind,
            )
          {
            Error(error) -> {
              process.send(reply, Error(runtime_core.live_core_error(error)))
              actor.continue(state)
            }
            Ok(#(core, id)) -> {
              process.send(reply, Ok(id))
              actor.continue(
                State(
                  ..install_phase_core(state, core),
                  active_tree_commit_delivery: Some(
                    ActiveTreeCommitDelivery(..active, acquired: True),
                  ),
                ),
              )
            }
          }
      }
    _ -> {
      process.send(
        reply,
        Error(tree_error.RuntimeFailure(
          "tree revertible factory is no longer active",
        )),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn handle_register_tree_revertible_disposal(
  state: State,
  revertible: TreeRevertible,
  handler: fn(TreeRevertible) -> Nil,
  reply: Subject(Result(Nil, tree_error.Error)),
) -> actor.Next(State, Msg) {
  case phase_core(state.phase) {
    Some(core) ->
      case
        runtime_core.tree_revertible_is_valid_on(
          core,
          revertible.address,
          revertible.selector,
          revertible.id,
        )
      {
        True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(..state, tree_revertible_disposals: [
              TreeRevertibleDisposal(revertible, handler),
              ..state.tree_revertible_disposals
            ]),
          )
        }
        False -> {
          process.send(
            reply,
            Error(tree_error.RuntimeFailure("tree revertible is disposed")),
          )
          actor.continue(state)
        }
      }
    None -> {
      process.send(reply, Error(tree_error.ClosedRuntime))
      actor.continue(state)
    }
  }
}

@target(erlang)
fn handle_register_tree_settlement(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  event_id: Int,
  handler: fn(tree_types.TreeCommitOutcome) -> Nil,
  reply: Subject(Result(Nil, tree_error.Error)),
) -> actor.Next(State, Msg) {
  case state.active_tree_commit_delivery, phase_core(state.phase) {
    Some(active), Some(_)
      if active.event_id == event_id
      && active.address == address
      && active.selector == selector
      && active.revision == Some(revision)
    -> {
      let callbacks =
        dict.get(state.tree_commit_settlements, #(address, selector, revision))
        |> result.unwrap([])
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..state,
          tree_commit_settlements: dict.insert(
            state.tree_commit_settlements,
            #(address, selector, revision),
            list.append(callbacks, [handler]),
          ),
        ),
      )
    }
    _, _ -> {
      process.send(
        reply,
        Error(tree_error.RuntimeFailure(
          "tree settlement registration is no longer active",
        )),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
fn finish_tree_commit_delivery(
  state: State,
  event_id: Int,
  down_monitor: Option(process.Monitor),
) -> actor.Next(State, Msg) {
  case state.active_tree_commit_delivery {
    Some(active) if active.event_id == event_id -> {
      case down_monitor {
        None -> process.demonitor_process(active.monitor)
        Some(_) -> Nil
      }
      let state =
        State(..state, active_tree_commit_delivery: None)
        |> fan_out_scoped(active.remaining_events)
      case state.active_tree_commit_delivery {
        Some(_) -> actor.continue(state)
        None -> {
          let replaying =
            list.append(
              state.replaying_messages,
              list.reverse(state.deferred_messages),
            )
          let replaying = case state.closing {
            True -> list.append(replaying, [Shutdown])
            False -> replaying
          }
          case replaying {
            [] -> Nil
            _ -> process.send(state.self, ReplayDeferred)
          }
          actor.continue(
            State(..state, deferred_messages: [], replaying_messages: replaying),
          )
        }
      }
    }
    _ -> actor.continue(state)
  }
}

@target(erlang)
fn settle_tree_commit(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  outcome: tree_types.TreeCommitOutcome,
) -> State {
  let key = #(address, selector, revision)
  case dict.get(state.tree_commit_settlements, key) {
    Error(_) -> state
    Ok(callbacks) -> {
      let _ =
        process.spawn_unlinked(fn() {
          list.each(callbacks, fn(callback) {
            case tree_scope_is_live(state.self, address, selector) {
              False -> Nil
              True -> {
                let worker = process.spawn_unlinked(fn() { callback(outcome) })
                let monitor = process.monitor(worker)
                process.new_selector()
                |> process.select_specific_monitor(monitor, fn(_) { Nil })
                |> process.selector_receive_forever
                process.demonitor_process(monitor)
              }
            }
          })
        })
      State(
        ..state,
        tree_commit_settlements: dict.delete(state.tree_commit_settlements, key),
      )
    }
  }
}

@target(erlang)
fn tree_scope_is_live(
  runtime: Subject(Msg),
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Bool {
  case process.subject_owner(runtime) {
    Error(_) -> False
    Ok(owner) ->
      case process.is_alive(owner) {
        False -> False
        True ->
          tree_branch_status(runtime, address, selector)
          != tree_types.BranchDisposed
      }
  }
}

@target(erlang)
fn handle_dispose_tree_revertible(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  id: tree_types.RevertibleId,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  case phase_core(state.phase) {
    None -> {
      process.send(reply, Error("tree revertible is disposed"))
      actor.continue(state)
    }
    Some(core) ->
      case
        runtime_core.dispose_tree_revertible_on(core, address, selector, id)
      {
        Error(error) -> {
          process.send(reply, Error(string.inspect(error)))
          actor.continue(state)
        }
        Ok(core) -> {
          let #(next, disposals) =
            take_tree_revertible_disposals(
              install_phase_core(state, core),
              address,
              selector,
              id,
            )
          process.send(reply, Ok(Nil))
          notify_tree_revertible_disposals(disposals)
          actor.continue(next)
        }
      }
  }
}

@target(erlang)
fn handle_revert_tree(
  state: State,
  address: String,
  selector: tree_types.CheckoutSelector,
  id: tree_types.RevertibleId,
  dispose: Bool,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  case state.phase {
    Ready(core, None) ->
      case runtime_core.revert_tree_on(core, address, selector, id) {
        Error(error) -> {
          process.send(reply, Error(string.inspect(error)))
          actor.continue(state)
        }
        Ok(#(core, events, outbound)) ->
          case
            case dispose {
              False -> Ok(core)
              True ->
                runtime_core.dispose_tree_revertible_on(
                  core,
                  address,
                  selector,
                  id,
                )
            }
          {
            Error(error) -> {
              process.send(reply, Error(string.inspect(error)))
              actor.continue(state)
            }
            Ok(core) -> {
              let #(next, outcome) = queue_or_send(state, core, None, outbound)
              let #(next, disposals) = case dispose {
                False -> #(next, [])
                True ->
                  take_tree_revertible_disposals(next, address, selector, id)
              }
              notify_tree_revertible_disposals(disposals)
              case outcome {
                Error(error) -> {
                  process.send(reply, Error(error))
                  actor.continue(next)
                }
                Ok(Nil) -> {
                  process.send(reply, Ok(Nil))
                  actor.continue(fan_out_scoped(next, events))
                }
              }
            }
          }
      }
    SuspendedPendingTree(_, reason) -> {
      process.send(reply, Error(reason))
      actor.continue(state)
    }
    Ready(_, Some(_)) | Connecting(_) | Reconnecting(_) | Failed(_) -> {
      process.send(
        reply,
        Error("tree revert requires a ready document connection"),
      )
      actor.continue(state)
    }
  }
}

@target(erlang)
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

@target(erlang)
fn notify_tree_revertible_disposals(
  disposals: List(TreeRevertibleDisposal),
) -> Nil {
  list.each(disposals, fn(disposal) {
    let _ =
      process.spawn_unlinked(fn() { disposal.handler(disposal.revertible) })
    Nil
  })
}

@target(erlang)
fn fail(state: State, reason: String) -> State {
  let state = finish_recovery_waiters(state, Error(reason))
  let state = abort_outcome_waiters(state)
  let state = abort_pending_summary(state)
  let state = retire_ordinary_delivery(retire_transport_work(state))
  let state = release_tree_transaction_caller(state)
  notify_waiters(state.phase, Error(reason))
  notify_session_lost(state)
  State(
    ..state,
    phase: Failed(reason),
    pending_reconnect: None,
    deferred_operations: [],
  )
}

@target(erlang)
fn retire_transport_work(state: State) -> State {
  case state.transport_work {
    Some(work) -> beam_work.cancel(work)
    None -> Nil
  }
  State(..state, transport_work: None)
}

@target(erlang)
fn retire_ordinary_delivery(state: State) -> State {
  case state.ordinary_delivery {
    Some(delivery) -> beam_work.cancel(delivery.work)
    None -> Nil
  }
  State(
    ..state,
    ordinary_delivery: None,
    ordinary_events: OrdinaryEvents([], []),
  )
}

@target(erlang)
fn finish_recovery_waiters(
  state: State,
  outcome: Result(Nil, String),
) -> State {
  case state.recovery_waiters {
    Some(waiters) -> {
      list.each(waiters, process.send(_, outcome))
      State(..state, recovery_waiters: None)
    }
    None -> state
  }
}

@target(erlang)
fn notify_presence(state: State, frame: PresenceFrame) -> Nil {
  list.each(state.presence_subscribers, fn(handler) { handler(frame) })
}

@target(erlang)
/// Announce a handshake that settled. The message carries the id and the
/// capability that a driver needs to join.
fn notify_presence_session(state: State, core: runtime_core.Core) -> Nil {
  notify_presence(
    state,
    PresenceSession(
      client_id: core.client_id,
      presence_v1: socket.supports_feature(
        state.supported_features,
        socket.feature_presence_v1,
      ),
    ),
  )
}

@target(erlang)
/// Announce that a live session ended, and only when one was live. A socket
/// that never reached `Ready`, and a socket that the runtime already knows is
/// closed, both hold no presence. The runtime must not report a lost presence
/// two times.
fn notify_session_lost(state: State) -> Nil {
  case state.phase {
    Ready(_, _) -> notify_presence(state, PresenceSessionLost)
    Connecting(_) | Reconnecting(_) | SuspendedPendingTree(_, _) | Failed(_) ->
      Nil
  }
}

@target(erlang)
fn notify_waiters(phase: Phase, result: Result(Nil, String)) -> Nil {
  case phase {
    Connecting(waiters) -> list.each(waiters, process.send(_, result))
    Ready(_, _) | Reconnecting(_) | SuspendedPendingTree(_, _) | Failed(_) ->
      Nil
  }
}

@target(erlang)
fn decode_or_suspend(
  state: State,
  payload: Json,
  decoder: Decoder(a),
  context: String,
  next: fn(a) -> actor.Next(State, Msg),
) -> actor.Next(State, Msg) {
  case json.parse(json.to_string(payload), decoder) {
    Ok(value) -> next(value)
    Error(error) ->
      actor.continue(suspend_or_fail(
        state,
        "failed to decode " <> context <> ": " <> string.inspect(error),
      ))
  }
}

@target(erlang)
fn now_milliseconds() -> Int {
  system_time(Millisecond)
}

@target(erlang)
type TimeUnit {
  Millisecond
}

@target(erlang)
@external(erlang, "os", "system_time")
fn system_time(unit: TimeUnit) -> Int
