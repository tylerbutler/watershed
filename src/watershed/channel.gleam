//// The closed sum of the channel kernels that the runtime can host, with the
//// dispatch in one module. There are parallel sums for the state, the
//// operations, the events, and the snapshots, with one dispatch function for
//// each operation that `runtime_core` needs.
////
//// The runtime routes everything through these sums, and it never names a
//// kernel directly. To add a kernel, add a variant to each sum here, and then
//// follow the compiler to every dispatch site. The compiler cannot point at
//// the sites that are not type-driven. Use this checklist for those:
//// - `wire/op`: add the wire codec for the channel operation.
//// - `channel`: extend the encode and decode of the summary payload, in
////   `encode_snapshot` and `snapshot_decoder`.
//// - `runtime_beam` and `runtime`: add the actor and runtime functions for the
////   edits and the reads.
//// - The fuzz model: extend the generators and the oracles for the behaviour of
////   the new channel.
////
//// A kernel stays pure and knows nothing about the runtime. This module wraps
//// the kernels only.

import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

import lattice_core/replica_id
import lattice_counters/g_counter.{type GCounter}
import lattice_counters/pn_counter.{type PNCounter}
import lattice_maps/lww_map
import lattice_maps/or_map
import lattice_registers/lww_register.{type LWWRegister}
import lattice_registers/mv_register.{type MVRegister}
import lattice_sequence/sequence.{type Sequence}
import lattice_sets/g_set.{type GSet}
import lattice_sets/or_set.{type ORSet}
import lattice_sets/two_p_set.{type TwoPSet}
import lattice_text/text.{type Text}
import watershed/claims_kernel
import watershed/counter_kernel
import watershed/directory_kernel
import watershed/fifo_work_queue_kernel
import watershed/fluid_ids
import watershed/g_counter_kernel
import watershed/g_set_kernel
import watershed/handle
import watershed/json_ot
import watershed/json_ot_kernel
import watershed/lww_clock
import watershed/lww_map_kernel
import watershed/lww_register_kernel
import watershed/map_kernel
import watershed/mv_register_kernel
import watershed/or_map_kernel
import watershed/or_set_kernel
import watershed/ot_client
import watershed/pact_map_kernel
import watershed/pn_counter_kernel
import watershed/register_map_kernel
import watershed/rich_text_ot
import watershed/rich_text_ot_kernel
import watershed/sequence_crdt_kernel
import watershed/task_manager_kernel
import watershed/text_crdt_kernel
import watershed/tree/history
import watershed/tree/types as tree_types
import watershed/tree_kernel
import watershed/two_p_set_kernel
import watershed/wire

/// The kinds of channel that a document can host. `type_to_string` and
/// `string_to_type` convert between this type and the `channelType` strings
/// of the wire.
pub type ChannelType {
  MapChannel
  CounterChannel
  PnCounterChannel
  GCounterChannel
  LwwRegisterChannel
  LwwMapChannel
  MvRegisterChannel
  OrMapChannel
  OrSetChannel
  GSetChannel
  TwoPSetChannel
  RegisterMapChannel
  ClaimsChannel
  TaskManagerChannel
  PactMapChannel
  JsonOtChannel
  DirectoryChannel
  FifoWorkQueueChannel
  SequenceCrdtChannel
  RichTextOtChannel
  TextCrdtChannel
  TreeChannel
}

/// The parameters that create a channel. Most channel types need their channel
/// type only. An OR-map also needs its value mode.
pub type ChannelInit {
  InitMap
  InitCounter
  InitPnCounter
  InitGCounter
  InitLwwRegister
  InitLwwMap
  InitMvRegister
  InitOrMap(mode: or_map_kernel.OrMapMode)
  InitOrSet
  InitGSet
  InitTwoPSet
  InitRegisterMap
  InitClaims
  InitTaskManager
  InitPactMap
  InitJsonOt
  InitDirectory
  InitFifoWorkQueue
  InitSequenceCrdt
  InitRichTextOt
  InitTextCrdt
  InitTree(state: tree_kernel.TreeState)
}

pub fn type_to_string(channel_type: ChannelType) -> String {
  case channel_type {
    MapChannel -> wire.channel_type_map
    CounterChannel -> wire.channel_type_counter
    PnCounterChannel -> wire.channel_type_pn_counter
    GCounterChannel -> wire.channel_type_g_counter
    LwwRegisterChannel -> wire.channel_type_lww_register
    LwwMapChannel -> wire.channel_type_lww_map
    MvRegisterChannel -> wire.channel_type_mv_register
    OrMapChannel -> wire.channel_type_or_map
    OrSetChannel -> wire.channel_type_or_set
    GSetChannel -> wire.channel_type_g_set
    TwoPSetChannel -> wire.channel_type_two_p_set
    RegisterMapChannel -> wire.channel_type_register_map
    ClaimsChannel -> wire.channel_type_claims
    TaskManagerChannel -> wire.channel_type_task_manager
    PactMapChannel -> wire.channel_type_pact_map
    JsonOtChannel -> wire.channel_type_json_ot
    DirectoryChannel -> wire.channel_type_directory
    FifoWorkQueueChannel -> wire.channel_type_fifo_work_queue
    SequenceCrdtChannel -> wire.channel_type_sequence_crdt
    RichTextOtChannel -> wire.channel_type_rich_text_ot
    TextCrdtChannel -> wire.channel_type_text_crdt
    TreeChannel -> "tree"
  }
}

pub fn fluid_type_to_string(channel_type: ChannelType) -> String {
  case channel_type {
    MapChannel -> "https://graph.microsoft.com/types/map"
    TreeChannel -> "https://graph.microsoft.com/types/tree"
    other -> "org.watershed/" <> type_to_string(other)
  }
}

pub fn fluid_attributes(channel_type: ChannelType) -> Json {
  let #(snapshot_version, package_version) = case channel_type {
    MapChannel -> #("0.2", "3.1.0")
    TreeChannel -> #("0.0.0", "3.1.0")
    _ -> #("1", "1")
  }
  json.object([
    #("type", json.string(fluid_type_to_string(channel_type))),
    #("snapshotFormatVersion", json.string(snapshot_version)),
    #("packageVersion", json.string(package_version)),
  ])
}

pub fn snapshot_format_version(snapshot: Snapshot) -> String {
  case snapshot {
    JsonOtWindowSnapshot(_) | RichTextOtWindowSnapshot(_) -> "2"
    MapSnapshot(_) -> "0.2"
    TreeSnapshot(_) -> "0.0.0"
    _ -> "1"
  }
}

pub fn snapshot_attributes(snapshot: Snapshot) -> Json {
  json.object([
    #("type", json.string(fluid_type_to_string(snapshot_type(snapshot)))),
    #("snapshotFormatVersion", json.string(snapshot_format_version(snapshot))),
    #(
      "packageVersion",
      json.string(case snapshot_type(snapshot) {
        MapChannel | TreeChannel -> "3.1.0"
        _ -> "1"
      }),
    ),
  ])
}

pub fn fluid_string_to_type(raw: String) -> Result(ChannelType, Nil) {
  case raw {
    "https://graph.microsoft.com/types/map" -> Ok(MapChannel)
    "https://graph.microsoft.com/types/tree" -> Ok(TreeChannel)
    _ ->
      case string.starts_with(raw, "org.watershed/") {
        True -> {
          let name = string.drop_start(raw, string.length("org.watershed/"))
          case name {
            "map" -> Error(Nil)
            _ -> string_to_type(name)
          }
        }
        False -> Error(Nil)
      }
  }
}

pub fn string_to_type(raw: String) -> Result(ChannelType, Nil) {
  case raw {
    _ if raw == wire.channel_type_map -> Ok(MapChannel)
    _ if raw == wire.channel_type_counter -> Ok(CounterChannel)
    _ if raw == wire.channel_type_pn_counter -> Ok(PnCounterChannel)
    _ if raw == wire.channel_type_g_counter -> Ok(GCounterChannel)
    _ if raw == wire.channel_type_lww_register -> Ok(LwwRegisterChannel)
    _ if raw == wire.channel_type_lww_map -> Ok(LwwMapChannel)
    _ if raw == wire.channel_type_mv_register -> Ok(MvRegisterChannel)
    _ if raw == wire.channel_type_or_map -> Ok(OrMapChannel)
    _ if raw == wire.channel_type_or_set -> Ok(OrSetChannel)
    _ if raw == wire.channel_type_g_set -> Ok(GSetChannel)
    _ if raw == wire.channel_type_two_p_set -> Ok(TwoPSetChannel)
    _ if raw == wire.channel_type_register_map -> Ok(RegisterMapChannel)
    _ if raw == wire.channel_type_claims -> Ok(ClaimsChannel)
    _ if raw == wire.channel_type_task_manager -> Ok(TaskManagerChannel)
    _ if raw == wire.channel_type_pact_map -> Ok(PactMapChannel)
    _ if raw == wire.channel_type_json_ot -> Ok(JsonOtChannel)
    _ if raw == wire.channel_type_directory -> Ok(DirectoryChannel)
    _ if raw == wire.channel_type_fifo_work_queue -> Ok(FifoWorkQueueChannel)
    _ if raw == wire.channel_type_sequence_crdt -> Ok(SequenceCrdtChannel)
    _ if raw == wire.channel_type_rich_text_ot -> Ok(RichTextOtChannel)
    _ if raw == wire.channel_type_text_crdt -> Ok(TextCrdtChannel)
    "tree" -> Ok(TreeChannel)
    _ -> Error(Nil)
  }
}

pub fn init_type(init: ChannelInit) -> ChannelType {
  case init {
    InitMap -> MapChannel
    InitCounter -> CounterChannel
    InitPnCounter -> PnCounterChannel
    InitGCounter -> GCounterChannel
    InitLwwRegister -> LwwRegisterChannel
    InitLwwMap -> LwwMapChannel
    InitMvRegister -> MvRegisterChannel
    InitOrMap(_) -> OrMapChannel
    InitOrSet -> OrSetChannel
    InitGSet -> GSetChannel
    InitTwoPSet -> TwoPSetChannel
    InitRegisterMap -> RegisterMapChannel
    InitClaims -> ClaimsChannel
    InitTaskManager -> TaskManagerChannel
    InitPactMap -> PactMapChannel
    InitJsonOt -> JsonOtChannel
    InitDirectory -> DirectoryChannel
    InitFifoWorkQueue -> FifoWorkQueueChannel
    InitSequenceCrdt -> SequenceCrdtChannel
    InitRichTextOt -> RichTextOtChannel
    InitTextCrdt -> TextCrdtChannel
    InitTree(_) -> TreeChannel
  }
}

/// Whether the merge behaviour of a channel is correct without a server
/// sequencer.
pub fn supports_p2p(channel_type: ChannelType) -> Bool {
  case channel_type {
    PnCounterChannel
    | GCounterChannel
    | LwwRegisterChannel
    | LwwMapChannel
    | MvRegisterChannel
    | OrMapChannel
    | OrSetChannel
    | GSetChannel
    | TwoPSetChannel
    | SequenceCrdtChannel
    | TextCrdtChannel -> True
    MapChannel
    | CounterChannel
    | RegisterMapChannel
    | ClaimsChannel
    | TaskManagerChannel
    | PactMapChannel
    | JsonOtChannel
    | DirectoryChannel
    | FifoWorkQueueChannel
    | RichTextOtChannel -> False
    TreeChannel -> False
  }
}

/// The kernel state of one channel.
pub type ChannelState {
  MapState(map_kernel.MapState)
  CounterState(counter_kernel.CounterState)
  PnCounterState(pn_counter_kernel.PnCounterState)
  GCounterState(g_counter_kernel.GCounterState)
  LwwRegisterState(lww_register_kernel.LwwRegisterState)
  LwwMapState(lww_map_kernel.LwwMapState)
  MvRegisterState(mv_register_kernel.MvRegisterState)
  OrMapState(or_map_kernel.OrMapState)
  OrSetState(or_set_kernel.OrSetState)
  GSetState(g_set_kernel.GSetState)
  TwoPSetState(two_p_set_kernel.TwoPSetState)
  RegisterMapState(register_map_kernel.RegisterMapState)
  ClaimsState(claims_kernel.ClaimsState)
  TaskManagerState(task_manager_kernel.TaskManagerState)
  PactMapState(pact_map_kernel.PactMapState)
  JsonOtState(json_ot_kernel.JsonOtState)
  DirectoryState(directory_kernel.DirectoryState)
  FifoWorkQueueState(fifo_work_queue_kernel.FifoWorkQueueState)
  SequenceCrdtState(sequence_crdt_kernel.SequenceCrdtState)
  RichTextOtState(rich_text_ot_kernel.RichTextOtState)
  TextCrdtState(text_crdt_kernel.TextCrdtState)
  TreeState(state: tree_kernel.TreeState)
}

/// A kernel operation as it goes through the runtime, in the in-flight queue
/// and in the ack matching, and over the wire, through `wire/op`.
pub type ChannelOperation {
  MapOperation(map_kernel.MapOperation)
  CounterOperation(counter_kernel.CounterOperation)
  PnCounterOperation(pn_counter_kernel.PnCounterOperation)
  GCounterOperation(g_counter_kernel.GCounterOperation)
  LwwRegisterOperation(lww_register_kernel.LwwRegisterOperation)
  LwwMapOperation(lww_map_kernel.LwwMapOperation)
  MvRegisterOperation(mv_register_kernel.MvRegisterOperation)
  OrMapOperation(or_map_kernel.OrMapOperation)
  OrSetOperation(or_set_kernel.OrSetOperation)
  GSetOperation(g_set_kernel.GSetOperation)
  TwoPSetOperation(two_p_set_kernel.TwoPSetOperation)
  RegisterMapOperation(register_map_kernel.WriteOperation)
  ClaimsOperation(claims_kernel.ClaimOperation)
  TaskManagerOperation(task_manager_kernel.TaskManagerOperation)
  PactMapOperation(pact_map_kernel.PactMapOperation)
  JsonOtOperation(json_ot_kernel.JsonOtWireOperation)
  /// A directory operation with the kernel `message_id` value that identifies
  /// this submission. Unlike the other kernels, the id travels *in the
  /// operation*. A remote client needs the client-sequence identity of the
  /// author to run the stale-instance filter (D12) and the sibling order (D9).
  /// The client_sequence_number of the runtime counts the operations of every
  /// channel together, and it would thus not equal the counter that the kernel
  /// keeps for each directory.
  DirectoryOperation(
    operation: directory_kernel.DirectoryOperation,
    message_id: Int,
  )
  FifoWorkQueueOperation(fifo_work_queue_kernel.FifoWorkQueueOperation)
  SequenceCrdtOperation(sequence_crdt_kernel.SequenceCrdtOperation)
  RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation)
  TextCrdtOperation(text_crdt_kernel.TextCrdtOperation)
  TreeOperation(commit: history.Commit)
}

/// A local mutation for the ack-free p2p lifecycle. See `apply_p2p_local`.
/// There is one variant for each public mutation of every kernel that
/// `supports_p2p` accepts. This is the smallest closed sum that can express
/// them, and each variant carries the same parameters as the kernel function.
/// Only those seven kernels accept a `P2pEdit` value. Every other channel
/// refuses one with `UnsupportedP2p`.
pub type P2pEdit {
  PnCounterEdit(amount: Int)
  GCounterIncrementEdit(amount: Int)
  LwwRegisterSetEdit(value: String, timestamp: Int)
  LwwMapSetEdit(key: String, value: String, timestamp: Int)
  LwwMapRemoveEdit(key: String, timestamp: Int)
  MvRegisterEdit(value: String)
  OrMapIncrementEdit(key: String, amount: Int)
  OrMapSetRegisterEdit(key: String, value: String, timestamp: Int)
  OrMapSetMvRegisterEdit(key: String, value: String)
  OrMapRemoveEdit(key: String)
  OrMapAddMemberEdit(key: String, member: String)
  OrMapRemoveMemberEdit(key: String, member: String)
  OrSetAddEdit(element: String)
  OrSetRemoveEdit(element: String)
  GSetAddEdit(element: String)
  TwoPSetAddEdit(element: String)
  TwoPSetRemoveEdit(element: String)
  SequenceCrdtInsertEdit(index: Int, value: Json)
  SequenceCrdtDeleteEdit(index: Int)
  SequenceCrdtMoveEdit(from_index: Int, to_index: Int)
  SequenceCrdtReplaceEdit(index: Int, value: Json)
  TextCrdtInsertEdit(index: Int, value: String)
  TextCrdtDeleteRangeEdit(start: Int, end: Int)
  TextCrdtReplaceRangeEdit(start: Int, end: Int, value: String)
  TextCrdtAppendEdit(value: String)
}

/// A kernel event. The runtime adds the address to it before the fan-out.
pub type ChannelEvent {
  MapEvent(map_kernel.MapEvent)
  CounterEvent(counter_kernel.CounterEvent)
  PnCounterEvent(pn_counter_kernel.PnCounterEvent)
  GCounterEvent(g_counter_kernel.GCounterEvent)
  LwwRegisterEvent(lww_register_kernel.LwwRegisterEvent)
  LwwMapEvent(lww_map_kernel.LwwMapEvent)
  MvRegisterEvent(mv_register_kernel.MvRegisterEvent)
  OrMapEvent(or_map_kernel.OrMapEvent)
  OrSetEvent(or_set_kernel.OrSetEvent)
  GSetEvent(g_set_kernel.GSetEvent)
  TwoPSetEvent(two_p_set_kernel.TwoPSetEvent)
  RegisterMapEvent(register_map_kernel.RegisterMapEvent)
  ClaimsEvent(claims_kernel.ClaimEvent)
  TaskManagerEvent(task_manager_kernel.TaskManagerEvent)
  PactMapEvent(pact_map_kernel.PactMapEvent)
  JsonOtEvent(json_ot_kernel.JsonOtEvent)
  DirectoryEvent(directory_kernel.DirectoryEvent)
  FifoWorkQueueEvent(fifo_work_queue_kernel.FifoWorkQueueEvent)
  SequenceCrdtEvent(sequence_crdt_kernel.SequenceCrdtEvent)
  RichTextOtEvent(rich_text_ot_kernel.RichTextOtEvent)
  TextCrdtEvent(text_crdt_kernel.TextCrdtEvent)
  TreeEvent(event: tree_kernel.TreeEvent)
  TreeCommitApplied(
    revision: fluid_ids.StableId,
    kind: tree_types.TreeCommitKind,
    local: Bool,
    revertible: Bool,
  )
  TreeCommitSettled(
    revision: fluid_ids.StableId,
    outcome: tree_types.TreeCommitOutcome,
  )
}

/// The state of a channel, in the form that the stored formats carry. Those
/// forms are the `snapshot` payload of the attach operation, and the `data`
/// payload of each channel in the summary blob.
pub type Snapshot {
  MapSnapshot(entries: List(#(String, Json)))
  CounterSnapshot(value: Int)
  PnCounterSnapshot(state: PNCounter)
  GCounterSnapshot(state: GCounter)
  LwwRegisterSnapshot(state: LWWRegister(String))
  LwwMapSnapshot(state: lww_map_kernel.LWWMap)
  MvRegisterSnapshot(state: MVRegister(String))
  OrMapSnapshot(mode: or_map_kernel.OrMapMode, state: or_map_kernel.ORMap)
  OrSetSnapshot(state: ORSet(String))
  GSetSnapshot(state: GSet(String))
  TwoPSetSnapshot(state: TwoPSet(String))
  RegisterMapSnapshot(registers: List(#(String, register_map_kernel.Register)))
  ClaimsSnapshot(entries: List(#(String, Json, Int)))
  TaskManagerSnapshot(queues: List(#(String, List(Int))))
  PactMapSnapshot(entries: List(#(String, pact_map_kernel.Pact)))
  JsonOtSnapshot(document: json_ot.JsonValue)
  JsonOtWindowSnapshot(
    window: ot_client.Window(json_ot.JsonValue, json_ot.Operation),
  )
  DirectorySnapshot(summary: directory_kernel.DirectorySummary)
  FifoWorkQueueSnapshot(
    queue: List(Json),
    jobs: List(#(String, fifo_work_queue_kernel.JobEntry)),
  )
  SequenceCrdtSummary(state: Sequence(Json))
  RichTextOtSnapshot(document: rich_text_ot.Document)
  RichTextOtWindowSnapshot(
    window: ot_client.Window(rich_text_ot.Document, rich_text_ot.Delta),
  )
  TextCrdtSummary(state: Text)
  TreeSnapshot(snapshot: tree_kernel.TreeSnapshot)
}

pub type Resolution {
  ClaimResolved(key: String, outcome: claims_kernel.ClaimOutcome)
  AcquireResolved(
    acquire_id: String,
    outcome: fifo_work_queue_kernel.AcquireOutcome,
  )
}

/// The *local* metadata of one kernel, which an in-flight operation carries
/// with the wire operation. Nothing serializes this metadata. A map operation
/// carries none. A counter checks the local message id that Fluid gives to each
/// pending increment.
pub type LocalOperationMeta {
  NoMeta
  CounterMeta(message_id: Int)
  PnCounterMeta(message_id: Int)
  GCounterMeta(message_id: Int)
  LwwRegisterMeta(message_id: Int)
  LwwMapMeta(message_id: Int)
  MvRegisterMeta(message_id: Int)
  OrMapMeta(message_id: Int)
  OrSetMeta(message_id: Int)
  GSetMeta(message_id: Int)
  TwoPSetMeta(message_id: Int)
  TaskManagerMeta(message_id: Int)
  DirectoryMeta(message_id: Int)
  SequenceCrdtMeta(message_id: Int)
  TextCrdtMeta(message_id: Int)
  TreeMeta(revision: fluid_ids.StableId)
}

/// The metadata that the sequencer assigns to a sequenced operation. The map
/// kernel and the counter kernel ignore it. A kernel that stores sequence
/// numbers reads `sequence_number`. Every path passes this value, so a new
/// kernel of that kind needs no other change.
pub type SequencedMeta {
  SequencedMeta(
    sequence_number: Int,
    last_seen_sequence_number: Int,
    minimum_sequence_number: Int,
    author: Int,
    self: Int,
    /// The set that a consensus proposal freezes its signoff list from. That
    /// set is the roster. On the live path it also contains this client and
    /// the author of the operation, which the runtime adds as a protection. To
    /// include too many clients is the safe direction here, because a signoff
    /// list without a connected client accepts too early.
    quorum: List(Int),
    /// The clients that are in the room at the sequence point of this
    /// operation. This is the roster itself, with no added clients.
    ///
    /// This field is separate from `quorum`, because the safe direction is the
    /// opposite one. A membership *test* that includes too many clients passes
    /// for a client that is not in the room, and it reports nothing.
    /// `TaskManager` uses this field to refuse a volunteer that is not a
    /// member. A lock queue thus stays a subset of the room, and the
    /// leave-driven release is thus complete.
    roster: List(Int),
    /// The reference sequence number of the author of the operation, which is
    /// what that client had seen at submit time. The stale-instance filter of
    /// the directory kernel (D12) reads it. The other kernels ignore it.
    /// `last_seen_sequence_number` is the watermark of the *local* client, and
    /// you cannot use it in place of this field.
    reference_sequence_number: Int,
    /// This is the container position, not the SharedTree commit ordinal.
    container_index_in_batch: Int,
    /// Keep the transport identity because consensus kernels use integer IDs.
    transport_author: Option(String),
  )
}

pub type ChannelError {
  /// An ack did not agree with the pending queue of the kernel. This error is
  /// fatal. The runtime routed an ack for an operation that the kernel never
  /// submitted, or it routed the acks out of order.
  UnexpectedAck(detail: String)
  /// The runtime dispatched an operation to a channel of a different kernel
  /// type. This error is fatal. The decoder reads an operation against the
  /// registry type for its address, so a mismatch here is a routing fault, and
  /// not bad input.
  WrongChannelType(detail: String)
  CorruptRemoteOperation(detail: String)
  OrMapOperationFailed(detail: String)
  /// A `P2pEdit` value or an operation does not match the kernel of the
  /// channel, or that kernel does not support ack-free p2p at all. See
  /// `supports_p2p`.
  ///
  /// This error also covers a refusal at the edit level from a kernel that
  /// does support p2p, for example an OR-map mode mismatch, or a sequence or
  /// text edit that is out of bounds. The p2p path has no pending queue to
  /// protect, so those refusals arrive here, and not in an error type of that
  /// kernel.
  UnsupportedP2p(detail: String)
  TreeFailure(error: tree_types.TreeError)
  MissingDocumentContext(detail: String)
  UnsupportedTreeOperation(detail: String)
  UnsupportedOtWindow(detail: String)
}

pub fn channel_type(state: ChannelState) -> ChannelType {
  case state {
    MapState(_) -> MapChannel
    CounterState(_) -> CounterChannel
    PnCounterState(_) -> PnCounterChannel
    GCounterState(_) -> GCounterChannel
    LwwRegisterState(_) -> LwwRegisterChannel
    LwwMapState(_) -> LwwMapChannel
    MvRegisterState(_) -> MvRegisterChannel
    OrMapState(_) -> OrMapChannel
    OrSetState(_) -> OrSetChannel
    GSetState(_) -> GSetChannel
    TwoPSetState(_) -> TwoPSetChannel
    RegisterMapState(_) -> RegisterMapChannel
    ClaimsState(_) -> ClaimsChannel
    TaskManagerState(_) -> TaskManagerChannel
    PactMapState(_) -> PactMapChannel
    JsonOtState(_) -> JsonOtChannel
    DirectoryState(_) -> DirectoryChannel
    FifoWorkQueueState(_) -> FifoWorkQueueChannel
    SequenceCrdtState(_) -> SequenceCrdtChannel
    RichTextOtState(_) -> RichTextOtChannel
    TextCrdtState(_) -> TextCrdtChannel
    TreeState(_) -> TreeChannel
  }
}

pub fn snapshot_type(snapshot: Snapshot) -> ChannelType {
  case snapshot {
    MapSnapshot(_) -> MapChannel
    CounterSnapshot(_) -> CounterChannel
    PnCounterSnapshot(_) -> PnCounterChannel
    GCounterSnapshot(_) -> GCounterChannel
    LwwRegisterSnapshot(_) -> LwwRegisterChannel
    LwwMapSnapshot(_) -> LwwMapChannel
    MvRegisterSnapshot(_) -> MvRegisterChannel
    OrMapSnapshot(_, _) -> OrMapChannel
    OrSetSnapshot(_) -> OrSetChannel
    GSetSnapshot(_) -> GSetChannel
    TwoPSetSnapshot(_) -> TwoPSetChannel
    RegisterMapSnapshot(_) -> RegisterMapChannel
    ClaimsSnapshot(_) -> ClaimsChannel
    TaskManagerSnapshot(_) -> TaskManagerChannel
    PactMapSnapshot(_) -> PactMapChannel
    JsonOtSnapshot(_) | JsonOtWindowSnapshot(_) -> JsonOtChannel
    DirectorySnapshot(_) -> DirectoryChannel
    FifoWorkQueueSnapshot(_, _) -> FifoWorkQueueChannel
    SequenceCrdtSummary(_) -> SequenceCrdtChannel
    RichTextOtSnapshot(_) | RichTextOtWindowSnapshot(_) -> RichTextOtChannel
    TextCrdtSummary(_) -> TextCrdtChannel
    TreeSnapshot(_) -> TreeChannel
  }
}

/// Build an empty channel for one client identity. The map kernel and the
/// counter kernel ignore `replica`. A kernel that is identified by replica uses
/// it as the local CRDT author. A reconnect keeps each existing channel state
/// under its original identity. A load from a summary or an attach calls
/// `from_snapshot` with the current id of the joining client, so that client
/// writes the future deltas.
pub fn new(init: ChannelInit, replica replica: String) -> ChannelState {
  case init {
    InitMap -> MapState(map_kernel.new())
    InitCounter -> CounterState(counter_kernel.new())
    InitPnCounter ->
      PnCounterState(pn_counter_kernel.new(replica_id.new(replica)))
    InitGCounter -> GCounterState(g_counter_kernel.new(replica_id.new(replica)))
    InitLwwRegister ->
      LwwRegisterState(lww_register_kernel.new(replica_id.new(replica)))
    InitLwwMap -> LwwMapState(lww_map_kernel.new(replica_id.new(replica)))
    InitMvRegister ->
      MvRegisterState(mv_register_kernel.new(replica_id.new(replica)))
    InitOrMap(mode) ->
      OrMapState(or_map_kernel.new(replica_id.new(replica), mode))
    InitOrSet -> OrSetState(or_set_kernel.new(replica_id.new(replica)))
    InitGSet -> GSetState(g_set_kernel.new())
    InitTwoPSet -> TwoPSetState(two_p_set_kernel.new())
    InitRegisterMap -> RegisterMapState(register_map_kernel.new())
    InitClaims -> ClaimsState(claims_kernel.new())
    InitTaskManager -> TaskManagerState(task_manager_kernel.new())
    InitPactMap -> PactMapState(pact_map_kernel.new())
    InitJsonOt -> JsonOtState(json_ot_kernel.new())
    InitDirectory -> DirectoryState(directory_kernel.new())
    InitFifoWorkQueue -> FifoWorkQueueState(fifo_work_queue_kernel.new())
    InitSequenceCrdt ->
      SequenceCrdtState(sequence_crdt_kernel.new(replica_id.new(replica)))
    InitRichTextOt -> RichTextOtState(rich_text_ot_kernel.new())
    InitTextCrdt -> TextCrdtState(text_crdt_kernel.new(replica_id.new(replica)))
    InitTree(state) -> TreeState(state)
  }
}

/// Build a channel again from a stored snapshot, with the behaviour of
/// `from_sequenced`. The contents of the snapshot become the confirmed state,
/// and nothing is pending.
///
/// The error arm reports invalid snapshot metadata or an OR-map value mode
/// that does not agree with the mode that the snapshot names.
pub fn from_snapshot(
  snapshot: Snapshot,
  replica replica: String,
) -> Result(ChannelState, String) {
  case snapshot {
    MapSnapshot(entries) -> Ok(MapState(map_kernel.from_sequenced(entries)))
    CounterSnapshot(value) ->
      Ok(CounterState(counter_kernel.from_summary(value)))
    PnCounterSnapshot(state) ->
      Ok(
        PnCounterState(pn_counter_kernel.from_sequenced(
          state,
          replica_id.new(replica),
        )),
      )
    GCounterSnapshot(state) ->
      Ok(
        GCounterState(g_counter_kernel.from_sequenced(
          state,
          replica_id.new(replica),
        )),
      )
    MvRegisterSnapshot(state) ->
      Ok(
        MvRegisterState(mv_register_kernel.from_sequenced(
          state,
          replica_id.new(replica),
        )),
      )
    LwwRegisterSnapshot(state) ->
      lww_register_kernel.from_sequenced(state, replica_id.new(replica))
      |> result.map(LwwRegisterState)
      |> result.map_error(lww_register_error_detail)
    LwwMapSnapshot(state) ->
      lww_map_kernel.from_sequenced(state, replica_id.new(replica))
      |> result.map(LwwMapState)
      |> result.map_error(lww_map_error_detail)
    OrMapSnapshot(mode, state) ->
      case or_map_kernel.from_sequenced(state, mode, replica_id.new(replica)) {
        Ok(kernel) -> Ok(OrMapState(kernel))
        Error(error) -> Error(or_map_kernel_error_detail(error))
      }
    OrSetSnapshot(state) ->
      Ok(
        OrSetState(or_set_kernel.from_sequenced(state, replica_id.new(replica))),
      )
    GSetSnapshot(state) -> Ok(GSetState(g_set_kernel.from_sequenced(state)))
    TwoPSetSnapshot(state) ->
      Ok(TwoPSetState(two_p_set_kernel.from_sequenced(state)))
    RegisterMapSnapshot(registers) ->
      Ok(RegisterMapState(register_map_kernel.from_summary(registers)))
    ClaimsSnapshot(entries) ->
      Ok(ClaimsState(claims_kernel.from_summary(entries)))
    TaskManagerSnapshot(queues) ->
      Ok(TaskManagerState(task_manager_kernel.from_summary(queues)))
    PactMapSnapshot(entries) ->
      Ok(PactMapState(pact_map_kernel.from_summary(entries)))
    JsonOtSnapshot(document) ->
      Ok(JsonOtState(json_ot_kernel.from_summary(document)))
    JsonOtWindowSnapshot(window) ->
      json_ot_kernel.from_window(window)
      |> result.map(JsonOtState)
      |> result.map_error(string.inspect)
    DirectorySnapshot(summary) ->
      Ok(DirectoryState(directory_kernel.from_summary(summary)))
    FifoWorkQueueSnapshot(queue, jobs) ->
      Ok(FifoWorkQueueState(fifo_work_queue_kernel.from_summary(queue, jobs)))
    SequenceCrdtSummary(state) ->
      Ok(
        SequenceCrdtState(sequence_crdt_kernel.from_sequenced(
          state,
          replica_id.new(replica),
        )),
      )
    RichTextOtSnapshot(document) ->
      Ok(RichTextOtState(rich_text_ot_kernel.from_summary(document)))
    RichTextOtWindowSnapshot(window) ->
      rich_text_ot_kernel.from_window(window)
      |> result.map(RichTextOtState)
      |> result.map_error(string.inspect)
    TextCrdtSummary(state) ->
      Ok(
        TextCrdtState(text_crdt_kernel.from_sequenced(
          state,
          replica_id.new(replica),
        )),
      )
    TreeSnapshot(_) -> Error("tree snapshot requires document context")
  }
}

/// Restore an OT summary against the document head and required history floor.
pub fn from_snapshot_at(
  snapshot: Snapshot,
  replica: String,
  head: Int,
  floor: Int,
) -> Result(ChannelState, ChannelError) {
  case snapshot {
    JsonOtSnapshot(document) -> {
      use _ <- result.try(legacy_ot_context(head, floor))
      restore_json_window(ot_client.Window(document, floor, head, []))
    }
    RichTextOtSnapshot(document) -> {
      use _ <- result.try(legacy_ot_context(head, floor))
      restore_rich_window(ot_client.Window(document, floor, head, []))
    }
    JsonOtWindowSnapshot(window) -> {
      use _ <- result.try(restore_json_window(window))
      use window <- result.try(
        ot_client.restore_window(window, head, floor)
        |> result.map_error(UnsupportedOtWindow),
      )
      restore_json_window(window)
    }
    RichTextOtWindowSnapshot(window) -> {
      use _ <- result.try(restore_rich_window(window))
      use window <- result.try(
        ot_client.restore_window(window, head, floor)
        |> result.map_error(UnsupportedOtWindow),
      )
      restore_rich_window(window)
    }
    _ ->
      from_snapshot(snapshot, replica: replica)
      |> result.map_error(CorruptRemoteOperation)
  }
}

fn legacy_ot_context(head: Int, floor: Int) -> Result(Nil, ChannelError) {
  case head >= 0 && floor == head {
    True -> Ok(Nil)
    False ->
      Error(UnsupportedOtWindow(
        "legacy OT summary has no required pre-head transform history",
      ))
  }
}

fn restore_json_window(
  window: ot_client.Window(json_ot.JsonValue, json_ot.Operation),
) -> Result(ChannelState, ChannelError) {
  json_ot_kernel.from_window(window)
  |> result.map(JsonOtState)
  |> result.map_error(fn(error) { UnsupportedOtWindow(string.inspect(error)) })
}

fn restore_rich_window(
  window: ot_client.Window(rich_text_ot.Document, rich_text_ot.Delta),
) -> Result(ChannelState, ChannelError) {
  rich_text_ot_kernel.from_window(window)
  |> result.map(RichTextOtState)
  |> result.map_error(fn(error) { UnsupportedOtWindow(string.inspect(error)) })
}

pub fn snapshot_at(
  state: ChannelState,
  head: Int,
  floor: Int,
) -> Result(Snapshot, ChannelError) {
  case state {
    JsonOtState(kernel) -> {
      use window <- result.try(
        ot_client.capture_window(json_ot_kernel.snapshot(kernel), head, floor)
        |> result.map_error(UnsupportedOtWindow),
      )
      use _ <- result.try(restore_json_window(window))
      Ok(JsonOtWindowSnapshot(window))
    }
    RichTextOtState(kernel) -> {
      use window <- result.try(
        ot_client.capture_window(
          rich_text_ot_kernel.snapshot(kernel),
          head,
          floor,
        )
        |> result.map_error(UnsupportedOtWindow),
      )
      use _ <- result.try(restore_rich_window(window))
      Ok(RichTextOtWindowSnapshot(window))
    }
    _ -> snapshot(state)
  }
}

/// The detail text of an or-map kernel error, for a caller that reports a
/// String.
fn or_map_kernel_error_detail(error: or_map_kernel.KernelError) -> String {
  case error {
    or_map_kernel.UnexpectedAck(detail)
    | or_map_kernel.UnexpectedRollback(detail)
    | or_map_kernel.ModeMismatch(detail)
    | or_map_kernel.CorruptDelta(detail)
    | or_map_kernel.NegativeTally(detail)
    | or_map_kernel.InvalidSetState(detail)
    | or_map_kernel.CounterExhausted(detail) -> detail
  }
}

/// The confirmed state, which contains the sequenced data only, as a summary
/// captures it. A tree snapshot still needs document context to encode.
pub fn snapshot(state: ChannelState) -> Result(Snapshot, ChannelError) {
  case state {
    MapState(kernel) -> Ok(MapSnapshot(map_kernel.sequenced_entries(kernel)))
    CounterState(kernel) -> Ok(CounterSnapshot(counter_sequenced_value(kernel)))
    PnCounterState(kernel) -> Ok(PnCounterSnapshot(kernel.sequenced))
    GCounterState(kernel) -> Ok(GCounterSnapshot(kernel.sequenced))
    LwwRegisterState(kernel) -> Ok(LwwRegisterSnapshot(kernel.sequenced))
    LwwMapState(kernel) -> Ok(LwwMapSnapshot(kernel.sequenced))
    MvRegisterState(kernel) -> Ok(MvRegisterSnapshot(kernel.sequenced))
    OrMapState(kernel) ->
      Ok(OrMapSnapshot(
        or_map_kernel.mode(kernel),
        or_map_kernel.sequenced(kernel),
      ))
    OrSetState(kernel) -> Ok(OrSetSnapshot(kernel.sequenced))
    GSetState(kernel) -> Ok(GSetSnapshot(kernel.sequenced))
    TwoPSetState(kernel) -> Ok(TwoPSetSnapshot(kernel.sequenced))
    RegisterMapState(kernel) ->
      Ok(RegisterMapSnapshot(register_map_kernel.summary_registers(kernel)))
    ClaimsState(kernel) ->
      Ok(ClaimsSnapshot(claims_kernel.summary_entries(kernel)))
    TaskManagerState(kernel) ->
      Ok(TaskManagerSnapshot(task_manager_kernel.summary_queues(kernel)))
    PactMapState(kernel) ->
      Ok(PactMapSnapshot(pact_map_kernel.summary_entries(kernel)))
    JsonOtState(kernel) ->
      Ok(JsonOtWindowSnapshot(json_ot_kernel.snapshot(kernel)))
    DirectoryState(kernel) ->
      Ok(DirectorySnapshot(directory_kernel.summary_tree(kernel)))
    FifoWorkQueueState(kernel) ->
      Ok(FifoWorkQueueSnapshot(
        fifo_work_queue_kernel.summary_queue(kernel),
        fifo_work_queue_kernel.summary_jobs(kernel),
      ))
    SequenceCrdtState(kernel) -> Ok(SequenceCrdtSummary(kernel.sequenced))
    RichTextOtState(kernel) ->
      Ok(RichTextOtWindowSnapshot(rich_text_ot_kernel.snapshot(kernel)))
    TextCrdtState(kernel) -> Ok(TextCrdtSummary(kernel.sequenced))
    TreeState(kernel) ->
      tree_kernel.snapshot(kernel)
      |> result.map(TreeSnapshot)
      |> result.map_error(TreeFailure)
  }
}

/// The value of the counter kernel is optimistic, because it contains the
/// pending increments. Subtract the amounts that have no ack, for the view of
/// the sequenced data only.
fn counter_sequenced_value(kernel: counter_kernel.CounterState) -> Int {
  list.fold(kernel.pending, kernel.value, fn(value, pending) {
    value - pending.increment_amount
  })
}

/// The current optimistic view, as an attach operation captures it. Every local
/// edit of a detached channel is pending, so this function must include them,
/// and `snapshot` does not.
pub fn attach_snapshot(state: ChannelState) -> Result(Snapshot, ChannelError) {
  case state {
    MapState(kernel) -> Ok(MapSnapshot(map_kernel.entries(kernel)))
    CounterState(kernel) -> Ok(CounterSnapshot(kernel.value))
    PnCounterState(kernel) -> Ok(PnCounterSnapshot(kernel.optimistic))
    GCounterState(kernel) -> Ok(GCounterSnapshot(kernel.optimistic))
    LwwRegisterState(kernel) -> Ok(LwwRegisterSnapshot(kernel.optimistic))
    LwwMapState(kernel) -> Ok(LwwMapSnapshot(kernel.optimistic))
    MvRegisterState(kernel) -> Ok(MvRegisterSnapshot(kernel.optimistic))
    OrMapState(kernel) ->
      Ok(OrMapSnapshot(
        or_map_kernel.mode(kernel),
        or_map_kernel.optimistic(kernel),
      ))
    OrSetState(kernel) -> Ok(OrSetSnapshot(kernel.optimistic))
    GSetState(kernel) -> Ok(GSetSnapshot(kernel.optimistic))
    TwoPSetState(kernel) -> Ok(TwoPSetSnapshot(kernel.optimistic))
    RegisterMapState(kernel) ->
      Ok(RegisterMapSnapshot(register_map_kernel.summary_registers(kernel)))
    ClaimsState(kernel) ->
      Ok(ClaimsSnapshot(claims_kernel.summary_entries(kernel)))
    TaskManagerState(kernel) ->
      Ok(TaskManagerSnapshot(task_manager_kernel.summary_queues(kernel)))
    // PactMap is a consensus kernel with no optimistic local state (like
    // task_manager); attach carries the confirmed summary.
    PactMapState(kernel) ->
      Ok(PactMapSnapshot(pact_map_kernel.summary_entries(kernel)))
    JsonOtState(kernel) ->
      case json_ot_kernel.view(kernel) {
        Ok(document) -> Ok(JsonOtSnapshot(document))
        Error(_) -> Ok(JsonOtSnapshot(json_ot_kernel.summary(kernel)))
      }
    DirectoryState(kernel) ->
      Ok(DirectorySnapshot(directory_kernel.attach_summary(kernel)))
    // The queue kernel keeps a single state (no pending/sequenced split), so
    // the optimistic attach view equals the confirmed summary; detached
    // adds/acquires are already folded into it and travel in the attach.
    FifoWorkQueueState(kernel) ->
      Ok(FifoWorkQueueSnapshot(
        fifo_work_queue_kernel.summary_queue(kernel),
        fifo_work_queue_kernel.summary_jobs(kernel),
      ))
    SequenceCrdtState(kernel) -> Ok(SequenceCrdtSummary(kernel.optimistic))
    RichTextOtState(kernel) ->
      case rich_text_ot_kernel.view(kernel) {
        Ok(document) -> Ok(RichTextOtSnapshot(document))
        Error(_) -> Ok(RichTextOtSnapshot(rich_text_ot_kernel.summary(kernel)))
      }
    TextCrdtState(kernel) -> Ok(TextCrdtSummary(kernel.optimistic))
    TreeState(_) ->
      Error(UnsupportedTreeOperation("tree attach requires document context"))
  }
}

pub fn attach_state(
  state: ChannelState,
  replica replica: String,
) -> Result(ChannelState, ChannelError) {
  case state {
    LwwMapState(kernel) ->
      Ok(
        LwwMapState(lww_map_kernel.promote_attach(
          lww_map_kernel.LwwMapState(
            ..kernel,
            replica_id: replica_id.new(replica),
          ),
        )),
      )
    LwwRegisterState(kernel) ->
      Ok(LwwRegisterState(
        lww_register_kernel.LwwRegisterState(
          ..kernel,
          replica_id: replica_id.new(replica),
          sequenced: kernel.optimistic,
          pending: [],
        ),
      ))
    OrMapState(kernel) -> Ok(OrMapState(or_map_kernel.promote_attach(kernel)))
    OrSetState(kernel) -> Ok(OrSetState(or_set_kernel.promote_attach(kernel)))
    GSetState(kernel) -> Ok(GSetState(g_set_kernel.promote_attach(kernel)))
    TwoPSetState(kernel) ->
      Ok(TwoPSetState(two_p_set_kernel.promote_attach(kernel)))
    SequenceCrdtState(kernel) ->
      Ok(SequenceCrdtState(sequence_crdt_kernel.promote_attach(kernel)))
    TextCrdtState(kernel) ->
      Ok(TextCrdtState(text_crdt_kernel.promote_attach(kernel)))
    DirectoryState(kernel) -> {
      let attached =
        directory_kernel.from_summary(directory_kernel.attach_summary(kernel))
      Ok(DirectoryState(
        directory_kernel.DirectoryState(
          ..attached,
          next_message_id: kernel.next_message_id,
        ),
      ))
    }
    MapState(_)
    | CounterState(_)
    | PnCounterState(_)
    | GCounterState(_)
    | MvRegisterState(_)
    | RegisterMapState(_)
    | ClaimsState(_)
    | TaskManagerState(_)
    | PactMapState(_)
    | JsonOtState(_)
    | FifoWorkQueueState(_)
    | RichTextOtState(_) ->
      case attach_snapshot(state) {
        Ok(snapshot) ->
          case from_snapshot(snapshot, replica: replica) {
            Ok(attached) -> Ok(attached)
            Error(_) -> Ok(state)
          }
        Error(_) -> Ok(state)
      }
    TreeState(_) ->
      Error(UnsupportedTreeOperation("tree attach requires document context"))
  }
}

/// Apply a sequenced operation from another client.
///
/// The function returns the new state, the events that it produced, and the
/// follow-up operations that the kernel *owes*. The runtime submits an owed
/// operation by itself, with a new CSN and a new in-flight entry, in reaction
/// to this operation. For example, a consensus kernel emits its own `Accept`
/// operation after it reads a `Set` operation from a peer. Most kernels owe
/// nothing and return an empty list. The runtime buffers the owed operations of
/// each channel, and it sends them after the current sequenced batch. See
/// `runtime_core.collect_released_operations`.
pub fn apply_remote(
  state: ChannelState,
  operation: ChannelOperation,
  meta: SequencedMeta,
) -> Result(
  #(ChannelState, List(ChannelEvent), List(ChannelOperation)),
  ChannelError,
) {
  case state, operation {
    TreeState(_), TreeOperation(_) ->
      Error(UnsupportedTreeOperation("tree receipt requires document context"))
    MapState(kernel), MapOperation(operation) -> {
      let #(kernel, events) = map_kernel.apply_remote(kernel, operation)
      Ok(#(MapState(kernel), list.map(events, MapEvent), []))
    }
    CounterState(kernel), CounterOperation(operation) -> {
      let #(kernel, events) = counter_kernel.apply_remote(kernel, operation)
      Ok(#(CounterState(kernel), list.map(events, CounterEvent), []))
    }
    PnCounterState(kernel), PnCounterOperation(operation) -> {
      let #(kernel, events) = pn_counter_kernel.apply_remote(kernel, operation)
      Ok(#(PnCounterState(kernel), list.map(events, PnCounterEvent), []))
    }
    GCounterState(kernel), GCounterOperation(operation) -> {
      let #(kernel, events) = g_counter_kernel.apply_remote(kernel, operation)
      Ok(#(GCounterState(kernel), list.map(events, GCounterEvent), []))
    }
    LwwRegisterState(kernel), LwwRegisterOperation(operation) ->
      case lww_register_kernel.apply_remote(kernel, operation) {
        Ok(#(kernel, events)) ->
          Ok(
            #(LwwRegisterState(kernel), list.map(events, LwwRegisterEvent), []),
          )
        Error(error) ->
          Error(CorruptRemoteOperation(lww_register_error_detail(error)))
      }
    LwwMapState(kernel), LwwMapOperation(operation) ->
      lww_map_kernel.apply_remote(kernel, operation)
      |> result.map(fn(pair) {
        #(LwwMapState(pair.0), list.map(pair.1, LwwMapEvent), [])
      })
      |> result.map_error(fn(error) {
        CorruptRemoteOperation(lww_map_error_detail(error))
      })
    MvRegisterState(kernel), MvRegisterOperation(operation) -> {
      let #(kernel, events) = mv_register_kernel.apply_remote(kernel, operation)
      Ok(#(MvRegisterState(kernel), list.map(events, MvRegisterEvent), []))
    }
    OrMapState(kernel), OrMapOperation(operation) ->
      case or_map_kernel.apply_remote(kernel, operation) {
        Ok(#(kernel, events)) ->
          Ok(#(OrMapState(kernel), list.map(events, OrMapEvent), []))
        Error(or_map_kernel.InvalidSetState(detail))
        | Error(or_map_kernel.CounterExhausted(detail)) ->
          Error(OrMapOperationFailed(detail))
        Error(or_map_kernel.CorruptDelta(detail))
        | Error(or_map_kernel.ModeMismatch(detail))
        | Error(or_map_kernel.NegativeTally(detail)) ->
          Error(CorruptRemoteOperation(detail))
        Error(or_map_kernel.UnexpectedAck(detail))
        | Error(or_map_kernel.UnexpectedRollback(detail)) ->
          Error(UnexpectedAck(detail))
      }
    OrSetState(kernel), OrSetOperation(operation) -> {
      let #(kernel, events) = or_set_kernel.apply_remote(kernel, operation)
      Ok(#(OrSetState(kernel), list.map(events, OrSetEvent), []))
    }
    GSetState(kernel), GSetOperation(operation) -> {
      let #(kernel, events) = g_set_kernel.apply_remote(kernel, operation)
      Ok(#(GSetState(kernel), list.map(events, GSetEvent), []))
    }
    TwoPSetState(kernel), TwoPSetOperation(operation) -> {
      let #(kernel, events) = two_p_set_kernel.apply_remote(kernel, operation)
      Ok(#(TwoPSetState(kernel), list.map(events, TwoPSetEvent), []))
    }
    RegisterMapState(kernel), RegisterMapOperation(operation) -> {
      let #(kernel, events) =
        register_map_kernel.apply_remote(
          kernel,
          operation,
          meta.sequence_number,
        )
      Ok(#(RegisterMapState(kernel), list.map(events, RegisterMapEvent), []))
    }
    ClaimsState(kernel), ClaimsOperation(operation) -> {
      let #(kernel, events) =
        claims_kernel.apply_remote(kernel, operation, meta.sequence_number)
      Ok(#(ClaimsState(kernel), list.map(events, ClaimsEvent), []))
    }
    TaskManagerState(kernel), TaskManagerOperation(operation) -> {
      let #(kernel, events) =
        task_manager_kernel.apply_remote(
          kernel,
          operation,
          meta.author,
          meta.roster,
        )
      Ok(#(TaskManagerState(kernel), list.map(events, TaskManagerEvent), []))
    }
    PactMapState(kernel), PactMapOperation(operation) ->
      apply_pact_map(kernel, operation, meta)
    JsonOtState(kernel), JsonOtOperation(operation) ->
      case
        json_ot_kernel.apply_remote(
          kernel,
          operation,
          meta.sequence_number,
          meta.minimum_sequence_number,
        )
      {
        Ok(#(kernel, events)) ->
          Ok(#(JsonOtState(kernel), list.map(events, JsonOtEvent), []))
        Error(json_ot_kernel.UnexpectedAck(detail)) ->
          Error(UnexpectedAck(detail))
        Error(json_ot_kernel.UnsupportedWindow(detail)) ->
          Error(UnsupportedOtWindow(detail))
        Error(json_ot_kernel.OtFailure(error)) ->
          Error(CorruptRemoteOperation(json_ot_error_detail(error)))
        Error(json_ot_kernel.UnsupportedHistory(name)) ->
          Error(CorruptRemoteOperation(
            "unsupported JSON OT history: "
            <> name
            <> "; preserve the history and request owner-approved recovery",
          ))
      }
    DirectoryState(kernel), DirectoryOperation(operation, message_id) -> {
      let #(kernel, events) =
        directory_kernel.apply_remote(
          kernel,
          operation,
          directory_sequenced_meta(meta, message_id),
          meta.self,
        )
      Ok(#(DirectoryState(kernel), list.map(events, DirectoryEvent), []))
    }
    FifoWorkQueueState(kernel), FifoWorkQueueOperation(operation) -> {
      let #(kernel, events) =
        fifo_work_queue_kernel.apply_remote(kernel, operation, meta.author)
      Ok(
        #(FifoWorkQueueState(kernel), list.map(events, FifoWorkQueueEvent), []),
      )
    }
    SequenceCrdtState(kernel), SequenceCrdtOperation(operation) -> {
      let #(kernel, events) =
        sequence_crdt_kernel.apply_remote(kernel, operation)
      Ok(#(SequenceCrdtState(kernel), list.map(events, SequenceCrdtEvent), []))
    }
    RichTextOtState(kernel), RichTextOtOperation(operation) ->
      case
        rich_text_ot_kernel.apply_remote(
          kernel,
          operation,
          meta.sequence_number,
          meta.minimum_sequence_number,
        )
      {
        Ok(#(kernel, events)) ->
          Ok(#(RichTextOtState(kernel), list.map(events, RichTextOtEvent), []))
        Error(rich_text_ot_kernel.UnexpectedAck(detail)) ->
          Error(UnexpectedAck(detail))
        Error(rich_text_ot_kernel.UnsupportedWindow(detail)) ->
          Error(UnsupportedOtWindow(detail))
        Error(rich_text_ot_kernel.RichTextOtFailure(error)) ->
          Error(CorruptRemoteOperation(rich_text_ot_error_detail(error)))
      }
    TextCrdtState(kernel), TextCrdtOperation(operation) -> {
      let #(kernel, events) = text_crdt_kernel.apply_remote(kernel, operation)
      Ok(#(TextCrdtState(kernel), list.map(events, TextCrdtEvent), []))
    }
    LwwMapState(_), _
    | LwwRegisterState(_), _
    | MapState(_), _
    | CounterState(_), _
    | PnCounterState(_), _
    | GCounterState(_), _
    | MvRegisterState(_), _
    | OrMapState(_), _
    | OrSetState(_), _
    | GSetState(_), _
    | TwoPSetState(_), _
    | RegisterMapState(_), _
    | ClaimsState(_), _
    | TaskManagerState(_), _
    | PactMapState(_), _
    | JsonOtState(_), _
    | DirectoryState(_), _
    | FifoWorkQueueState(_), _
    | SequenceCrdtState(_), _
    | RichTextOtState(_), _
    | TextCrdtState(_), _
    | TreeState(_), _
    -> Error(wrong_channel_type(state, "remote op"))
  }
}

/// Apply a sequenced PactMap operation. A `Set` operation goes to `apply_set`,
/// which can owe an `Accept` operation when this client is a signoff. An
/// `Accept` operation goes to `apply_accept`. A local operation and a remote
/// operation both take this path, and the runtime uses `is_own_operation` only
/// to reclaim the in-flight entry. The PactMap of FluidFramework applies an
/// operation at its sequence point, whoever wrote it.
fn apply_pact_map(
  kernel: pact_map_kernel.PactMapState,
  operation: pact_map_kernel.PactMapOperation,
  meta: SequencedMeta,
) -> Result(
  #(ChannelState, List(ChannelEvent), List(ChannelOperation)),
  ChannelError,
) {
  case operation {
    pact_map_kernel.Set(_, _, _) -> {
      let #(kernel, events, reaction) =
        pact_map_kernel.apply_set(
          kernel,
          operation,
          meta.sequence_number,
          meta.quorum,
          meta.self,
        )
      Ok(#(
        PactMapState(kernel),
        list.map(events, PactMapEvent),
        pact_map_reaction_operations(reaction),
      ))
    }
    pact_map_kernel.Accept(key) ->
      case
        pact_map_kernel.apply_accept(
          kernel,
          key,
          meta.author,
          meta.sequence_number,
        )
      {
        Ok(#(kernel, events)) ->
          Ok(#(PactMapState(kernel), list.map(events, PactMapEvent), []))
        Error(pact_map_kernel.UnexpectedAccept(_, _, detail)) ->
          Error(CorruptRemoteOperation(detail))
      }
  }
}

/// The reaction to a PactMap `Set` operation, as an owed operation at the
/// channel level. The runtime submits it by itself.
fn pact_map_reaction_operations(
  reaction: pact_map_kernel.SetReaction,
) -> List(ChannelOperation) {
  case reaction {
    pact_map_kernel.OweAccept(operation) -> [PactMapOperation(operation)]
    pact_map_kernel.NoReaction -> []
  }
}

/// Whether a channel applies its *own* sequenced operations through
/// `apply_remote`, which is the path of a remote operation, and not through the
/// optimistic `ack_local`. A consensus kernel, such as PactMap, takes effect at
/// the sequence point only, whoever wrote the operation. The runtime thus
/// reclaims the in-flight entry and then applies the operation with
/// `apply_remote`. Every optimistic kernel returns `False` and acks the
/// operation locally.
pub fn applies_own_on_sequence(state: ChannelState) -> Bool {
  case state {
    PactMapState(_) -> True
    MapState(_)
    | CounterState(_)
    | PnCounterState(_)
    | GCounterState(_)
    | LwwRegisterState(_)
    | LwwMapState(_)
    | MvRegisterState(_)
    | OrMapState(_)
    | OrSetState(_)
    | GSetState(_)
    | TwoPSetState(_)
    | RegisterMapState(_)
    | ClaimsState(_)
    | TaskManagerState(_)
    | JsonOtState(_)
    | DirectoryState(_)
    | FifoWorkQueueState(_)
    | SequenceCrdtState(_)
    | RichTextOtState(_)
    | TextCrdtState(_)
    | TreeState(_) -> False
  }
}

/// Apply a sequenced membership leave to a channel. The named client left the
/// collaboration session at `leave_sequence_number`.
///
/// A consensus kernel or a queue kernel that tracks state for each client
/// settles that state deterministically. PactMap removes the outstanding
/// signoffs of that client, so a pending value that waits on it can settle.
/// FifoWorkQueue returns the jobs of that client to the queue.
/// TaskManager removes that client from every task queue. A kernel with no
/// membership behaviour does nothing. The runtime calls this function on every
/// attached channel when it receives a `"leave"` system message.
pub fn on_leave(
  state: ChannelState,
  client_id: Int,
  leave_sequence_number: Int,
) -> #(ChannelState, List(ChannelEvent)) {
  case state {
    PactMapState(kernel) -> {
      let #(kernel, events) =
        pact_map_kernel.remove_member(kernel, client_id, leave_sequence_number)
      #(PactMapState(kernel), list.map(events, PactMapEvent))
    }
    FifoWorkQueueState(kernel) -> {
      let #(kernel, events) =
        fifo_work_queue_kernel.remove_client(kernel, Some(client_id))
      #(FifoWorkQueueState(kernel), list.map(events, FifoWorkQueueEvent))
    }
    TaskManagerState(kernel) -> {
      let #(kernel, events) =
        task_manager_kernel.remove_client(kernel, client_id)
      #(TaskManagerState(kernel), list.map(events, TaskManagerEvent))
    }
    MapState(_)
    | CounterState(_)
    | PnCounterState(_)
    | GCounterState(_)
    | LwwRegisterState(_)
    | LwwMapState(_)
    | MvRegisterState(_)
    | OrMapState(_)
    | OrSetState(_)
    | GSetState(_)
    | TwoPSetState(_)
    | RegisterMapState(_)
    | ClaimsState(_)
    | JsonOtState(_)
    | DirectoryState(_)
    | SequenceCrdtState(_)
    | RichTextOtState(_)
    | TextCrdtState(_)
    | TreeState(_) -> #(state, [])
  }
}

/// Build the `SequencedMeta` value of the directory kernel, from the metadata
/// at the channel level and the kernel `message_id` of the operation, which is
/// its client-sequence identity.
fn directory_sequenced_meta(
  meta: SequencedMeta,
  message_id: Int,
) -> directory_kernel.SequencedMeta {
  directory_kernel.SequencedMeta(
    author: meta.author,
    sequence_number: meta.sequence_number,
    reference_sequence_number: meta.reference_sequence_number,
    client_sequence_number: message_id,
  )
}

fn directory_error_detail(error: directory_kernel.KernelError) -> String {
  case error {
    directory_kernel.UnexpectedAck(_, detail) -> "directory ack: " <> detail
    directory_kernel.UnexpectedRollback(_, detail) ->
      "directory rollback: " <> detail
    directory_kernel.PathNotFound(path) -> "directory path not found: " <> path
    directory_kernel.InvalidName(name) -> "directory invalid name: " <> name
    directory_kernel.InvariantViolation(detail) ->
      "directory invariant: " <> detail
  }
}

/// Commit an acked local operation, which moves it from `pending` to
/// `sequenced`.
pub fn ack_local(
  state: ChannelState,
  operation: ChannelOperation,
  local: LocalOperationMeta,
  meta: SequencedMeta,
) -> Result(
  #(ChannelState, List(ChannelEvent), Option(Resolution)),
  ChannelError,
) {
  case state, operation {
    TreeState(_), TreeOperation(_) ->
      Error(UnsupportedTreeOperation("tree receipt requires document context"))
    MapState(kernel), MapOperation(operation) ->
      case map_kernel.ack_local(kernel, operation) {
        Ok(kernel) -> Ok(#(MapState(kernel), [], None))
        Error(map_kernel.UnexpectedAck(_, detail)) ->
          Error(UnexpectedAck(detail))
      }
    CounterState(kernel), CounterOperation(operation) ->
      case local {
        CounterMeta(message_id) ->
          case
            counter_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(CounterState(kernel), [], None))
            Error(counter_kernel.UnexpectedAck(_, detail))
            | Error(counter_kernel.UnexpectedRollback(_, detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta ->
          Error(UnexpectedAck("counter ack is missing its local message id"))
        PnCounterMeta(_) ->
          Error(UnexpectedAck("counter ack has pn-counter metadata"))
        GCounterMeta(_) ->
          Error(UnexpectedAck("counter ack has g-counter metadata"))
        LwwRegisterMeta(_) ->
          Error(UnexpectedAck("counter ack has LWW register metadata"))
        LwwMapMeta(_) ->
          Error(UnexpectedAck("counter ack has LWW map metadata"))
        MvRegisterMeta(_) ->
          Error(UnexpectedAck("counter ack has mv-register metadata"))
        OrMapMeta(_) -> Error(UnexpectedAck("counter ack has or-map metadata"))
        OrSetMeta(_) -> Error(UnexpectedAck("counter ack has or-set metadata"))
        GSetMeta(_) -> Error(UnexpectedAck("counter ack has g-set metadata"))
        TwoPSetMeta(_) ->
          Error(UnexpectedAck("counter ack has two-p-set metadata"))
        TaskManagerMeta(_) ->
          Error(UnexpectedAck("counter ack has task-manager metadata"))
        DirectoryMeta(_) ->
          Error(UnexpectedAck("counter ack has directory metadata"))
        SequenceCrdtMeta(_) ->
          Error(UnexpectedAck("counter ack has sequence CRDT metadata"))
        TextCrdtMeta(_) ->
          Error(UnexpectedAck("counter ack has text CRDT metadata"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    PnCounterState(kernel), PnCounterOperation(operation) ->
      case local {
        PnCounterMeta(message_id) ->
          case
            pn_counter_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(PnCounterState(kernel), [], None))
            Error(pn_counter_kernel.UnexpectedAck(_, detail))
            | Error(pn_counter_kernel.UnexpectedRollback(_, detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta ->
          Error(UnexpectedAck("pn-counter ack is missing its local message id"))
        CounterMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has counter metadata"))
        GCounterMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has g-counter metadata"))
        LwwRegisterMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has LWW register metadata"))
        LwwMapMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has LWW map metadata"))
        MvRegisterMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has mv-register metadata"))
        OrMapMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has or-map metadata"))
        OrSetMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has or-set metadata"))
        GSetMeta(_) -> Error(UnexpectedAck("pn-counter ack has g-set metadata"))
        TwoPSetMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has two-p-set metadata"))
        TaskManagerMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has task-manager metadata"))
        DirectoryMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has directory metadata"))
        SequenceCrdtMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has sequence CRDT metadata"))
        TextCrdtMeta(_) ->
          Error(UnexpectedAck("pn-counter ack has text CRDT metadata"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    GCounterState(kernel), GCounterOperation(operation) ->
      case local {
        GCounterMeta(message_id) ->
          case
            g_counter_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(GCounterState(kernel), [], None))
            Error(g_counter_kernel.UnexpectedAck(_, detail))
            | Error(g_counter_kernel.UnexpectedRollback(_, detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("g-counter ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    LwwRegisterState(kernel), LwwRegisterOperation(operation) ->
      case local {
        LwwRegisterMeta(message_id) ->
          lww_register_kernel.ack_local_with_message_id(
            kernel,
            operation,
            message_id,
          )
          |> result.map(fn(kernel) { #(LwwRegisterState(kernel), [], None) })
          |> result.map_error(fn(error) {
            UnexpectedAck(lww_register_error_detail(error))
          })
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck(
            "LWW register ack is missing its local message id",
          ))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    LwwMapState(kernel), LwwMapOperation(operation) ->
      case local {
        LwwMapMeta(message_id) ->
          lww_map_kernel.ack_local_with_message_id(
            kernel,
            operation,
            message_id,
          )
          |> result.map(fn(kernel) { #(LwwMapState(kernel), [], None) })
          |> result.map_error(fn(error) {
            UnexpectedAck(lww_map_error_detail(error))
          })
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("LWW map ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    MvRegisterState(kernel), MvRegisterOperation(operation) ->
      case local {
        MvRegisterMeta(message_id) ->
          case
            mv_register_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(MvRegisterState(kernel), [], None))
            Error(mv_register_kernel.UnexpectedAck(_, detail))
            | Error(mv_register_kernel.UnexpectedRollback(_, detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("mv-register ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    OrMapState(kernel), OrMapOperation(operation) ->
      case local {
        OrMapMeta(message_id) ->
          case
            or_map_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(OrMapState(kernel), [], None))
            Error(or_map_kernel.InvalidSetState(detail))
            | Error(or_map_kernel.CounterExhausted(detail)) ->
              Error(OrMapOperationFailed(detail))
            Error(or_map_kernel.UnexpectedAck(detail))
            | Error(or_map_kernel.UnexpectedRollback(detail)) ->
              Error(UnexpectedAck(detail))
            Error(or_map_kernel.ModeMismatch(detail))
            | Error(or_map_kernel.CorruptDelta(detail))
            | Error(or_map_kernel.NegativeTally(detail)) ->
              Error(CorruptRemoteOperation(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_) ->
          Error(UnexpectedAck("or-map ack is missing its local message id"))
        OrSetMeta(_) -> Error(UnexpectedAck("or-map ack has or-set metadata"))
        GSetMeta(_) -> Error(UnexpectedAck("or-map ack has g-set metadata"))
        TwoPSetMeta(_) ->
          Error(UnexpectedAck("or-map ack has two-p-set metadata"))
        TaskManagerMeta(_) ->
          Error(UnexpectedAck("or-map ack has task-manager metadata"))
        DirectoryMeta(_) ->
          Error(UnexpectedAck("or-map ack has directory metadata"))
        SequenceCrdtMeta(_) ->
          Error(UnexpectedAck("or-map ack has sequence CRDT metadata"))
        TextCrdtMeta(_) ->
          Error(UnexpectedAck("or-map ack has text CRDT metadata"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    OrSetState(kernel), OrSetOperation(operation) ->
      case local {
        OrSetMeta(message_id) ->
          case
            or_set_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(OrSetState(kernel), [], None))
            Error(or_set_kernel.UnexpectedAck(detail))
            | Error(or_set_kernel.UnexpectedRollback(detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("or-set ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    GSetState(kernel), GSetOperation(operation) ->
      case local {
        GSetMeta(message_id) ->
          case
            g_set_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(GSetState(kernel), [], None))
            Error(g_set_kernel.UnexpectedAck(detail))
            | Error(g_set_kernel.UnexpectedRollback(detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("g-set ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    TwoPSetState(kernel), TwoPSetOperation(operation) ->
      case local {
        TwoPSetMeta(message_id) ->
          case
            two_p_set_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(TwoPSetState(kernel), [], None))
            Error(two_p_set_kernel.UnexpectedAck(detail))
            | Error(two_p_set_kernel.UnexpectedRollback(detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("two-p-set ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    RegisterMapState(kernel), RegisterMapOperation(operation) -> {
      let #(kernel, events, _is_winner) =
        register_map_kernel.ack_local(kernel, operation, meta.sequence_number)
      Ok(#(RegisterMapState(kernel), list.map(events, RegisterMapEvent), None))
    }
    ClaimsState(kernel), ClaimsOperation(operation) ->
      case claims_kernel.ack_local(kernel, operation, meta.sequence_number) {
        Ok(#(kernel, events, outcome)) ->
          Ok(#(
            ClaimsState(kernel),
            list.map(events, ClaimsEvent),
            Some(ClaimResolved(operation.key, outcome)),
          ))
        Error(claims_kernel.UnexpectedAck(_, detail))
        | Error(claims_kernel.UnexpectedRollback(_, detail))
        | Error(claims_kernel.AlreadyPendingLocally(detail)) ->
          Error(UnexpectedAck(detail))
      }
    TaskManagerState(kernel), TaskManagerOperation(operation) ->
      case local {
        TaskManagerMeta(message_id) ->
          case
            task_manager_kernel.ack_local(
              kernel,
              operation,
              meta.self,
              message_id,
              meta.roster,
            )
          {
            Ok(#(kernel, events)) ->
              Ok(#(
                TaskManagerState(kernel),
                list.map(events, TaskManagerEvent),
                None,
              ))
            Error(task_manager_kernel.UnexpectedAck(_, detail))
            | Error(task_manager_kernel.UnexpectedRollback(_, detail))
            | Error(task_manager_kernel.UnexpectedResubmit(_, detail))
            | Error(task_manager_kernel.NotAssigned(detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck(
            "task-manager ack is missing its local message id",
          ))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    JsonOtState(kernel), JsonOtOperation(operation) ->
      case
        json_ot_kernel.ack_local(
          kernel,
          operation,
          meta.sequence_number,
          meta.minimum_sequence_number,
        )
      {
        Ok(#(kernel, events)) ->
          Ok(#(JsonOtState(kernel), list.map(events, JsonOtEvent), None))
        Error(json_ot_kernel.UnsupportedWindow(detail)) ->
          Error(UnsupportedOtWindow(detail))
        Error(json_ot_kernel.UnexpectedAck(detail)) ->
          Error(UnexpectedAck(detail))
        Error(json_ot_kernel.OtFailure(error)) ->
          Error(CorruptRemoteOperation(json_ot_error_detail(error)))
        Error(json_ot_kernel.UnsupportedHistory(name)) ->
          Error(CorruptRemoteOperation(
            "unsupported JSON OT history: "
            <> name
            <> "; preserve the history and request owner-approved recovery",
          ))
      }
    DirectoryState(kernel), DirectoryOperation(operation, message_id) ->
      case local {
        DirectoryMeta(_) ->
          case
            directory_kernel.ack_local(
              kernel,
              operation,
              directory_sequenced_meta(meta, message_id),
            )
          {
            Ok(kernel) -> Ok(#(DirectoryState(kernel), [], None))
            Error(error) -> Error(UnexpectedAck(directory_error_detail(error)))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | SequenceCrdtMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck("directory ack is missing its local metadata"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    FifoWorkQueueState(kernel), FifoWorkQueueOperation(operation) -> {
      // The queue kernel is non-optimistic: the own operation takes effect
      // here, on ack. An `Acquire` yields its outcome — won the head, or found
      // the queue empty — surfaced as an `AcquireResolved` resolution so the
      // submitting caller learns which, since a losing acquire emits no event.
      let #(kernel, events, outcome) =
        fifo_work_queue_kernel.ack_local(kernel, operation, meta.self)
      let resolution = case operation, outcome {
        fifo_work_queue_kernel.Acquire(acquire_id), Some(outcome) ->
          Some(AcquireResolved(acquire_id, outcome))
        fifo_work_queue_kernel.Acquire(_), None -> None
        fifo_work_queue_kernel.Add(_), _ -> None
        fifo_work_queue_kernel.Complete(_), _ -> None
        fifo_work_queue_kernel.Release(_), _ -> None
      }
      Ok(#(
        FifoWorkQueueState(kernel),
        list.map(events, FifoWorkQueueEvent),
        resolution,
      ))
    }
    SequenceCrdtState(kernel), SequenceCrdtOperation(operation) ->
      case local {
        SequenceCrdtMeta(message_id) ->
          case
            sequence_crdt_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(SequenceCrdtState(kernel), [], None))
            Error(sequence_crdt_kernel.UnexpectedAck(detail))
            | Error(sequence_crdt_kernel.UnexpectedRollback(detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | TextCrdtMeta(_) ->
          Error(UnexpectedAck(
            "sequence CRDT ack is missing its local message id",
          ))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    RichTextOtState(kernel), RichTextOtOperation(operation) ->
      case
        rich_text_ot_kernel.ack_local(
          kernel,
          operation,
          meta.sequence_number,
          meta.minimum_sequence_number,
        )
      {
        Ok(#(kernel, events)) ->
          Ok(#(RichTextOtState(kernel), list.map(events, RichTextOtEvent), None))
        Error(rich_text_ot_kernel.UnsupportedWindow(detail)) ->
          Error(UnsupportedOtWindow(detail))
        Error(rich_text_ot_kernel.UnexpectedAck(detail)) ->
          Error(UnexpectedAck(detail))
        Error(rich_text_ot_kernel.RichTextOtFailure(error)) ->
          Error(CorruptRemoteOperation(rich_text_ot_error_detail(error)))
      }
    TextCrdtState(kernel), TextCrdtOperation(operation) ->
      case local {
        TextCrdtMeta(message_id) ->
          case
            text_crdt_kernel.ack_local_with_message_id(
              kernel,
              operation,
              message_id,
            )
          {
            Ok(kernel) -> Ok(#(TextCrdtState(kernel), [], None))
            Error(text_crdt_kernel.UnexpectedAck(detail))
            | Error(text_crdt_kernel.UnexpectedRollback(detail)) ->
              Error(UnexpectedAck(detail))
          }
        NoMeta
        | CounterMeta(_)
        | PnCounterMeta(_)
        | GCounterMeta(_)
        | LwwRegisterMeta(_)
        | LwwMapMeta(_)
        | MvRegisterMeta(_)
        | OrMapMeta(_)
        | OrSetMeta(_)
        | GSetMeta(_)
        | TwoPSetMeta(_)
        | TaskManagerMeta(_)
        | DirectoryMeta(_)
        | SequenceCrdtMeta(_) ->
          Error(UnexpectedAck("text CRDT ack is missing its local message id"))
        TreeMeta(_) -> Error(UnexpectedAck("tree metadata on a non-tree ack"))
      }
    LwwMapState(_), _
    | LwwRegisterState(_), _
    | MapState(_), _
    | CounterState(_), _
    | PnCounterState(_), _
    | GCounterState(_), _
    | MvRegisterState(_), _
    | OrMapState(_), _
    | OrSetState(_), _
    | GSetState(_), _
    | TwoPSetState(_), _
    | RegisterMapState(_), _
    | ClaimsState(_), _
    | TaskManagerState(_), _
    | PactMapState(_), _
    | JsonOtState(_), _
    | DirectoryState(_), _
    | FifoWorkQueueState(_), _
    | SequenceCrdtState(_), _
    | RichTextOtState(_), _
    | TextCrdtState(_), _
    | TreeState(_), _
    -> Error(wrong_channel_type(state, "local ack"))
  }
}

/// A detail string for a person to read, for a grow-only counter edit that the
/// kernel refused. The p2p path has no pending queue, so the caller sees this
/// refusal as a `UnsupportedP2p` channel error.
fn g_counter_edit_detail(error: g_counter_kernel.EditError) -> String {
  case error {
    g_counter_kernel.NegativeIncrement(amount) ->
      "g-counter increment must not be negative, got " <> int.to_string(amount)
  }
}

/// Describe a register failure for the channel and runtime error paths.
pub fn lww_register_error_detail(
  error: lww_register_kernel.KernelError,
) -> String {
  case error {
    lww_register_kernel.UnexpectedAck(_, detail)
    | lww_register_kernel.UnexpectedRollback(_, detail)
    | lww_register_kernel.InvalidState(detail) -> detail
    lww_register_kernel.Clock(lww_clock.InvalidTimestamp(value)) ->
      "invalid LWW timestamp: " <> int.to_string(value)
    lww_register_kernel.Clock(lww_clock.ClockExhausted) -> "LWW clock exhausted"
    lww_register_kernel.DecodeError(_) -> "invalid LWW register JSON"
  }
}

pub fn lww_map_error_detail(error: lww_map_kernel.KernelError) -> String {
  case error {
    lww_map_kernel.UnexpectedAck(_, detail)
    | lww_map_kernel.UnexpectedRollback(_, detail)
    | lww_map_kernel.InvalidState(detail) -> detail
    lww_map_kernel.Clock(lww_clock.InvalidTimestamp(value)) ->
      "invalid LWW timestamp: " <> int.to_string(value)
    lww_map_kernel.Clock(lww_clock.ClockExhausted) -> "LWW clock exhausted"
    lww_map_kernel.UnsupportedPruning(timestamp) ->
      "unsupported LWW map pruning timestamp: " <> int.to_string(timestamp)
    lww_map_kernel.DecodeError(_) -> "invalid LWW map JSON"
  }
}

/// A detail string for a person to read, for a failure in the pure json0
/// algebra. The caller puts it in a `ChannelError` value.
fn json_ot_error_detail(error: json_ot.OtError) -> String {
  case error {
    json_ot.BadPath(detail) -> "json0 bad path: " <> detail
    json_ot.BadValue(detail) -> "json0 bad value: " <> detail
    json_ot.UnknownSubtype(name) -> "json0 unknown subtype: " <> name
    json_ot.UnsupportedInstruction(name) ->
      "json0 unsupported instruction: " <> name
    json_ot.MalformedComponent(detail) ->
      "json0 malformed component: " <> detail
  }
}

/// A detail string for a person to read, for a failure in the pure rich-text
/// algebra. The caller puts it in a `ChannelError` value.
fn rich_text_ot_error_detail(error: rich_text_ot.Error) -> String {
  case error {
    rich_text_ot.Malformed(component, reason) ->
      "RichTextOt malformed " <> component <> ": " <> reason
    rich_text_ot.InvalidApply(reason) -> "RichTextOt invalid apply: " <> reason
    rich_text_ot.InvalidBoundary(offset) ->
      "RichTextOt invalid boundary at offset " <> int.to_string(offset)
  }
}

/// Write a local p2p edit and merge its delta into the confirmed state and the
/// visible state, in one transition. There is no pending entry and no
/// acknowledgement.
///
/// The function accepts a channel that `supports_p2p` permits, with the
/// `P2pEdit` variant of that channel. Every other combination returns
/// `UnsupportedP2p`, and it never does nothing quietly. Those combinations are
/// a channel that p2p does not support, and an edit for a different kernel.
///
/// Every kernel that p2p supports has its own `p2p_*` function, which writes
/// its delta and merges that delta into `sequenced` and `optimistic` directly.
/// See `text_crdt_kernel.commit_p2p` for an example. No such path touches `pending`
/// or calls an `ack_local` function.
pub fn apply_p2p_local(
  state: ChannelState,
  edit: P2pEdit,
) -> Result(#(ChannelState, List(ChannelEvent), ChannelOperation), ChannelError) {
  case state, edit {
    LwwMapState(kernel), LwwMapSetEdit(key, value, timestamp) ->
      lww_map_kernel.p2p_set(kernel, key, value, timestamp)
      |> result.map(fn(result) {
        #(
          LwwMapState(result.0),
          list.map(result.1, LwwMapEvent),
          LwwMapOperation(result.2),
        )
      })
      |> result.map_error(fn(error) {
        UnsupportedP2p(lww_map_error_detail(error))
      })
    LwwMapState(kernel), LwwMapRemoveEdit(key, timestamp) ->
      lww_map_kernel.p2p_remove(kernel, key, timestamp)
      |> result.map(fn(result) {
        #(
          LwwMapState(result.0),
          list.map(result.1, LwwMapEvent),
          LwwMapOperation(result.2),
        )
      })
      |> result.map_error(fn(error) {
        UnsupportedP2p(lww_map_error_detail(error))
      })
    LwwRegisterState(kernel), LwwRegisterSetEdit(value, timestamp) ->
      lww_register_kernel.p2p_set(kernel, value, timestamp)
      |> result.map(fn(result) {
        #(
          LwwRegisterState(result.0),
          list.map(result.1, LwwRegisterEvent),
          LwwRegisterOperation(result.2),
        )
      })
      |> result.map_error(fn(error) {
        UnsupportedP2p(lww_register_error_detail(error))
      })
    MvRegisterState(kernel), MvRegisterEdit(value) -> {
      let #(kernel, events, operation) =
        mv_register_kernel.p2p_set(kernel, value)
      Ok(#(
        MvRegisterState(kernel),
        list.map(events, MvRegisterEvent),
        MvRegisterOperation(operation),
      ))
    }
    PnCounterState(kernel), PnCounterEdit(amount) -> {
      let #(kernel, events, operation) =
        pn_counter_kernel.p2p_update(kernel, amount)
      Ok(#(
        PnCounterState(kernel),
        list.map(events, PnCounterEvent),
        PnCounterOperation(operation),
      ))
    }
    GCounterState(kernel), GCounterIncrementEdit(amount) ->
      case g_counter_kernel.p2p_increment(kernel, amount) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            GCounterState(kernel),
            list.map(events, GCounterEvent),
            GCounterOperation(operation),
          ))
        Error(error) -> Error(UnsupportedP2p(g_counter_edit_detail(error)))
      }
    OrMapState(kernel), OrMapIncrementEdit(key, amount) ->
      case or_map_kernel.p2p_increment(kernel, key, amount) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            OrMapState(kernel),
            list.map(events, OrMapEvent),
            OrMapOperation(operation),
          ))
        Error(error) -> Error(or_map_p2p_error(error))
      }
    OrMapState(kernel), OrMapSetRegisterEdit(key, value, timestamp) ->
      case or_map_kernel.p2p_set_register(kernel, key, value, timestamp) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            OrMapState(kernel),
            list.map(events, OrMapEvent),
            OrMapOperation(operation),
          ))
        Error(error) -> Error(or_map_p2p_error(error))
      }
    OrMapState(kernel), OrMapAddMemberEdit(key, member) ->
      case or_map_kernel.p2p_add_member(kernel, key, member) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            OrMapState(kernel),
            list.map(events, OrMapEvent),
            OrMapOperation(operation),
          ))
        Error(error) -> Error(or_map_p2p_error(error))
      }
    OrMapState(kernel), OrMapRemoveMemberEdit(key, member) ->
      case or_map_kernel.p2p_remove_member(kernel, key, member) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            OrMapState(kernel),
            list.map(events, OrMapEvent),
            OrMapOperation(operation),
          ))
        Error(error) -> Error(or_map_p2p_error(error))
      }
    OrMapState(kernel), OrMapSetMvRegisterEdit(key, value) ->
      case or_map_kernel.p2p_set_mv_register(kernel, key, value) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            OrMapState(kernel),
            list.map(events, OrMapEvent),
            OrMapOperation(operation),
          ))
        Error(error) -> Error(or_map_p2p_error(error))
      }
    OrMapState(kernel), OrMapRemoveEdit(key) ->
      case or_map_kernel.p2p_remove(kernel, key) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            OrMapState(kernel),
            list.map(events, OrMapEvent),
            OrMapOperation(operation),
          ))
        Error(error) -> Error(or_map_p2p_error(error))
      }
    OrSetState(kernel), OrSetAddEdit(element) -> {
      let #(kernel, events, operation) = or_set_kernel.p2p_add(kernel, element)
      Ok(#(
        OrSetState(kernel),
        list.map(events, OrSetEvent),
        OrSetOperation(operation),
      ))
    }
    OrSetState(kernel), OrSetRemoveEdit(element) -> {
      let #(kernel, events, operation) =
        or_set_kernel.p2p_remove(kernel, element)
      Ok(#(
        OrSetState(kernel),
        list.map(events, OrSetEvent),
        OrSetOperation(operation),
      ))
    }
    GSetState(kernel), GSetAddEdit(element) -> {
      let #(kernel, events, operation) = g_set_kernel.p2p_add(kernel, element)
      Ok(#(
        GSetState(kernel),
        list.map(events, GSetEvent),
        GSetOperation(operation),
      ))
    }
    TwoPSetState(kernel), TwoPSetAddEdit(element) -> {
      let #(kernel, events, operation) =
        two_p_set_kernel.p2p_add(kernel, element)
      Ok(#(
        TwoPSetState(kernel),
        list.map(events, TwoPSetEvent),
        TwoPSetOperation(operation),
      ))
    }
    TwoPSetState(kernel), TwoPSetRemoveEdit(element) -> {
      let #(kernel, events, operation) =
        two_p_set_kernel.p2p_remove(kernel, element)
      Ok(#(
        TwoPSetState(kernel),
        list.map(events, TwoPSetEvent),
        TwoPSetOperation(operation),
      ))
    }
    SequenceCrdtState(kernel), SequenceCrdtInsertEdit(index, value) ->
      case sequence_crdt_kernel.p2p_insert(kernel, index, value) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            SequenceCrdtState(kernel),
            list.map(events, SequenceCrdtEvent),
            SequenceCrdtOperation(operation),
          ))
        Error(error) -> Error(sequence_p2p_error(error))
      }
    SequenceCrdtState(kernel), SequenceCrdtDeleteEdit(index) ->
      case sequence_crdt_kernel.p2p_delete(kernel, index) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            SequenceCrdtState(kernel),
            list.map(events, SequenceCrdtEvent),
            SequenceCrdtOperation(operation),
          ))
        Error(error) -> Error(sequence_p2p_error(error))
      }
    SequenceCrdtState(kernel), SequenceCrdtMoveEdit(from_index, to_index) ->
      case sequence_crdt_kernel.p2p_move(kernel, from_index, to_index) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            SequenceCrdtState(kernel),
            list.map(events, SequenceCrdtEvent),
            SequenceCrdtOperation(operation),
          ))
        Error(error) -> Error(sequence_p2p_error(error))
      }
    SequenceCrdtState(kernel), SequenceCrdtReplaceEdit(index, value) ->
      case sequence_crdt_kernel.p2p_replace(kernel, index, value) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            SequenceCrdtState(kernel),
            list.map(events, SequenceCrdtEvent),
            SequenceCrdtOperation(operation),
          ))
        Error(error) -> Error(sequence_p2p_error(error))
      }
    TextCrdtState(kernel), TextCrdtInsertEdit(index, value) ->
      case text_crdt_kernel.p2p_insert(kernel, index, value) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            TextCrdtState(kernel),
            list.map(events, TextCrdtEvent),
            TextCrdtOperation(operation),
          ))
        Error(error) -> Error(text_p2p_error(error))
      }
    TextCrdtState(kernel), TextCrdtDeleteRangeEdit(start, end) ->
      case text_crdt_kernel.p2p_delete_range(kernel, start, end) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            TextCrdtState(kernel),
            list.map(events, TextCrdtEvent),
            TextCrdtOperation(operation),
          ))
        Error(error) -> Error(text_p2p_error(error))
      }
    TextCrdtState(kernel), TextCrdtReplaceRangeEdit(start, end, value) ->
      case text_crdt_kernel.p2p_replace_range(kernel, start, end, value) {
        Ok(#(kernel, events, operation)) ->
          Ok(#(
            TextCrdtState(kernel),
            list.map(events, TextCrdtEvent),
            TextCrdtOperation(operation),
          ))
        Error(error) -> Error(text_p2p_error(error))
      }
    TextCrdtState(kernel), TextCrdtAppendEdit(value) -> {
      let #(kernel, events, operation) =
        text_crdt_kernel.p2p_append(kernel, value)
      Ok(#(
        TextCrdtState(kernel),
        list.map(events, TextCrdtEvent),
        TextCrdtOperation(operation),
      ))
    }
    LwwMapState(_), _
    | LwwRegisterState(_), _
    | MapState(_), _
    | CounterState(_), _
    | PnCounterState(_), _
    | GCounterState(_), _
    | MvRegisterState(_), _
    | OrMapState(_), _
    | OrSetState(_), _
    | GSetState(_), _
    | TwoPSetState(_), _
    | RegisterMapState(_), _
    | ClaimsState(_), _
    | TaskManagerState(_), _
    | PactMapState(_), _
    | JsonOtState(_), _
    | DirectoryState(_), _
    | FifoWorkQueueState(_), _
    | SequenceCrdtState(_), _
    | RichTextOtState(_), _
    | TextCrdtState(_), _
    | TreeState(_), _
    -> Error(unsupported_p2p(state, "local p2p edit"))
  }
}

/// Merge a remote p2p operation directly into the confirmed state and the
/// visible state. There is no sequence metadata, and there is no pending entry
/// to reclaim. This is the ack-free equivalent of `apply_remote`.
///
/// None of the seven kernels that p2p supports reads `SequencedMeta`, and none
/// of them owes a follow-up operation. This function thus calls `apply_remote`
/// with a zeroed metadata value, and it discards the list of owed operations.
/// Any other channel, and an operation that does not match the kernel of the
/// channel, returns `UnsupportedP2p`.
pub fn apply_p2p_remote(
  state: ChannelState,
  operation: ChannelOperation,
) -> Result(#(ChannelState, List(ChannelEvent)), ChannelError) {
  case supports_p2p(channel_type(state)) {
    False -> Error(unsupported_p2p(state, "remote p2p op"))
    True ->
      case apply_remote(state, operation, zeroed_meta()) {
        Ok(#(state, events, _owed)) -> Ok(#(state, events))
        // A mismatched operation is bad p2p input here, not a runtime routing
        // bug.
        Error(WrongChannelType(_)) ->
          Error(unsupported_p2p(state, "remote p2p op"))
        Error(error) -> Error(error)
      }
  }
}

/// The metadata that `apply_remote` requires, for the p2p path, which has no
/// metadata. This value is safe, because every kernel that `supports_p2p`
/// permits ignores it.
fn zeroed_meta() -> SequencedMeta {
  SequencedMeta(
    sequence_number: 0,
    last_seen_sequence_number: 0,
    minimum_sequence_number: 0,
    author: 0,
    self: 0,
    quorum: [],
    roster: [],
    reference_sequence_number: 0,
    container_index_in_batch: 0,
    transport_author: None,
  )
}

/// Merge the whole channel snapshot of a peer into the state of this channel.
/// This is the full-state equivalent of `apply_p2p_remote`.
///
/// Every kernel that p2p supports merges the incoming CRDT state as a lattice
/// join, into the confirmed state and the visible state. A merge is thus
/// idempotent, and it never discards a winner or a local edit. A snapshot for
/// a different kernel, and a snapshot for a channel that does not support
/// ack-free p2p at all, both return `UnsupportedP2p`.
pub fn merge_p2p_snapshot(
  state: ChannelState,
  snapshot: Snapshot,
) -> Result(#(ChannelState, List(ChannelEvent)), ChannelError) {
  case state, snapshot {
    PnCounterState(kernel), PnCounterSnapshot(other) -> {
      let #(kernel, events) = pn_counter_kernel.p2p_merge(kernel, other)
      Ok(#(PnCounterState(kernel), list.map(events, PnCounterEvent)))
    }
    GCounterState(kernel), GCounterSnapshot(other) -> {
      let #(kernel, events) = g_counter_kernel.p2p_merge(kernel, other)
      Ok(#(GCounterState(kernel), list.map(events, GCounterEvent)))
    }
    MvRegisterState(kernel), MvRegisterSnapshot(other) -> {
      let #(kernel, events) = mv_register_kernel.p2p_merge(kernel, other)
      Ok(#(MvRegisterState(kernel), list.map(events, MvRegisterEvent)))
    }
    LwwRegisterState(kernel), LwwRegisterSnapshot(other) ->
      lww_register_kernel.p2p_merge(kernel, other)
      |> result.map(fn(pair) {
        #(LwwRegisterState(pair.0), list.map(pair.1, LwwRegisterEvent))
      })
      |> result.map_error(fn(error) {
        CorruptRemoteOperation(lww_register_error_detail(error))
      })
    LwwMapState(kernel), LwwMapSnapshot(other) ->
      lww_map_kernel.p2p_merge(kernel, other)
      |> result.map(fn(pair) {
        #(LwwMapState(pair.0), list.map(pair.1, LwwMapEvent))
      })
      |> result.map_error(fn(error) {
        CorruptRemoteOperation(lww_map_error_detail(error))
      })
    OrMapState(kernel), OrMapSnapshot(mode, other) ->
      case or_map_kernel.mode(kernel) == mode {
        False -> Error(UnsupportedP2p("OR-map snapshot mode mismatch"))
        True ->
          case or_map_kernel.p2p_merge(kernel, other) {
            Ok(#(kernel, events)) ->
              Ok(#(OrMapState(kernel), list.map(events, OrMapEvent)))
            Error(error) -> Error(or_map_p2p_error(error))
          }
      }
    OrSetState(kernel), OrSetSnapshot(other) -> {
      let #(kernel, events) = or_set_kernel.p2p_merge(kernel, other)
      Ok(#(OrSetState(kernel), list.map(events, OrSetEvent)))
    }
    GSetState(kernel), GSetSnapshot(other) -> {
      let #(kernel, events) = g_set_kernel.p2p_merge(kernel, other)
      Ok(#(GSetState(kernel), list.map(events, GSetEvent)))
    }
    TwoPSetState(kernel), TwoPSetSnapshot(other) -> {
      let #(kernel, events) = two_p_set_kernel.p2p_merge(kernel, other)
      Ok(#(TwoPSetState(kernel), list.map(events, TwoPSetEvent)))
    }
    SequenceCrdtState(kernel), SequenceCrdtSummary(other) -> {
      let #(kernel, events) = sequence_crdt_kernel.p2p_merge(kernel, other)
      Ok(#(SequenceCrdtState(kernel), list.map(events, SequenceCrdtEvent)))
    }
    TextCrdtState(kernel), TextCrdtSummary(other) -> {
      let #(kernel, events) = text_crdt_kernel.p2p_merge(kernel, other)
      Ok(#(TextCrdtState(kernel), list.map(events, TextCrdtEvent)))
    }
    LwwMapState(_), _
    | LwwRegisterState(_), _
    | MapState(_), _
    | CounterState(_), _
    | PnCounterState(_), _
    | GCounterState(_), _
    | MvRegisterState(_), _
    | OrMapState(_), _
    | OrSetState(_), _
    | GSetState(_), _
    | TwoPSetState(_), _
    | RegisterMapState(_), _
    | ClaimsState(_), _
    | TaskManagerState(_), _
    | PactMapState(_), _
    | JsonOtState(_), _
    | DirectoryState(_), _
    | FifoWorkQueueState(_), _
    | SequenceCrdtState(_), _
    | RichTextOtState(_), _
    | TextCrdtState(_), _
    | TreeState(_), _
    -> Error(unsupported_p2p(state, "remote p2p snapshot"))
  }
}

/// Convert an error of the or-map kernel into a `ChannelError` value, for the
/// p2p paths. A mode mismatch is a refusal at the p2p level, because there is
/// no pending queue to protect. Every other error uses the same conversion as
/// the server-backed `apply_remote` and `ack_local` paths.
fn or_map_p2p_error(error: or_map_kernel.KernelError) -> ChannelError {
  case error {
    or_map_kernel.ModeMismatch(detail) -> UnsupportedP2p(detail)
    or_map_kernel.InvalidSetState(detail)
    | or_map_kernel.CounterExhausted(detail) -> OrMapOperationFailed(detail)
    or_map_kernel.CorruptDelta(detail) | or_map_kernel.NegativeTally(detail) ->
      CorruptRemoteOperation(detail)
    or_map_kernel.UnexpectedAck(detail)
    | or_map_kernel.UnexpectedRollback(detail) -> UnexpectedAck(detail)
  }
}

fn sequence_p2p_error(error: sequence_crdt_kernel.EditError) -> ChannelError {
  UnsupportedP2p(sequence_crdt_kernel.edit_error_detail(error))
}

fn text_p2p_error(error: text_crdt_kernel.EditError) -> ChannelError {
  UnsupportedP2p(text_crdt_kernel.edit_error_detail(error))
}

fn unsupported_p2p(state: ChannelState, context: String) -> ChannelError {
  UnsupportedP2p(
    context
    <> " does not match the "
    <> type_to_string(channel_type(state))
    <> " channel it was routed to",
  )
}

/// Take an operation that the kernel released onto the wire while it processed
/// an ack. That operation comes from the one-operation-in-flight buffer
/// promotion of json0. A json0 channel produces such an operation. Every other
/// channel returns `None`.
pub fn take_outbound(
  state: ChannelState,
) -> #(ChannelState, Option(ChannelOperation)) {
  case state {
    JsonOtState(kernel) -> {
      let #(kernel, out) = json_ot_kernel.take_outbound(kernel)
      #(JsonOtState(kernel), option.map(out, JsonOtOperation))
    }

    RichTextOtState(kernel) -> {
      let #(kernel, out) = rich_text_ot_kernel.take_outbound(kernel)
      #(RichTextOtState(kernel), option.map(out, RichTextOtOperation))
    }
    MapState(_)
    | CounterState(_)
    | PnCounterState(_)
    | GCounterState(_)
    | LwwRegisterState(_)
    | LwwMapState(_)
    | MvRegisterState(_)
    | OrMapState(_)
    | OrSetState(_)
    | GSetState(_)
    | TwoPSetState(_)
    | RegisterMapState(_)
    | ClaimsState(_)
    | TaskManagerState(_)
    | PactMapState(_)
    | DirectoryState(_)
    | FifoWorkQueueState(_)
    | SequenceCrdtState(_)
    | TextCrdtState(_)
    | TreeState(_) -> #(state, None)
  }
}

/// Resolve an OT send against the current confirmed document.
pub fn send_operation(
  state: ChannelState,
  operation: ChannelOperation,
  reference: Int,
) -> Result(ChannelOperation, String) {
  case state, operation {
    JsonOtState(kernel), JsonOtOperation(_) ->
      json_ot_kernel.pending_wire(kernel, reference)
      |> option.to_result("JSON OT send has no pending operation")
      |> result.map(JsonOtOperation)
    RichTextOtState(kernel), RichTextOtOperation(_) ->
      rich_text_ot_kernel.pending_wire(kernel, reference)
      |> option.to_result("rich-text OT send has no pending operation")
      |> result.map(RichTextOtOperation)
    _, JsonOtOperation(_) | _, RichTextOtOperation(_) ->
      Error("OT send does not match the registered channel")
    _, _ -> Ok(operation)
  }
}

fn wrong_channel_type(state: ChannelState, context: String) -> ChannelError {
  WrongChannelType(
    context
    <> " does not match the "
    <> type_to_string(channel_type(state))
    <> " channel it was routed to",
  )
}

/// Whether the sequenced echo of a local operation has the shape that this
/// client submitted. This is the check on the FIFO ack matching.
pub fn same_shape(ours: ChannelOperation, echoed: ChannelOperation) -> Bool {
  case ours, echoed {
    TreeOperation(ours), TreeOperation(echoed) ->
      ours.revision == echoed.revision && ours.originator == echoed.originator
    MapOperation(ours), MapOperation(echoed) -> same_map_shape(ours, echoed)
    CounterOperation(counter_kernel.Increment(ours)),
      CounterOperation(counter_kernel.Increment(echoed))
    -> ours == echoed
    PnCounterOperation(pn_counter_kernel.Update(our_amount, our_delta)),
      PnCounterOperation(pn_counter_kernel.Update(echoed_amount, echoed_delta))
    -> our_amount == echoed_amount && our_delta == echoed_delta
    GCounterOperation(g_counter_kernel.Increment(our_amount, our_delta)),
      GCounterOperation(g_counter_kernel.Increment(echoed_amount, echoed_delta))
    -> our_amount == echoed_amount && our_delta == echoed_delta
    MvRegisterOperation(ours), MvRegisterOperation(echoed) -> ours == echoed
    LwwRegisterOperation(ours), LwwRegisterOperation(echoed) -> ours == echoed
    LwwMapOperation(ours), LwwMapOperation(echoed) -> ours == echoed
    OrMapOperation(ours), OrMapOperation(echoed) ->
      same_or_map_shape(ours, echoed)
    OrSetOperation(ours), OrSetOperation(echoed) ->
      same_or_set_shape(ours, echoed)
    GSetOperation(ours), GSetOperation(echoed) -> same_g_set_shape(ours, echoed)
    TwoPSetOperation(ours), TwoPSetOperation(echoed) ->
      same_two_p_set_shape(ours, echoed)
    RegisterMapOperation(ours), RegisterMapOperation(echoed) ->
      ours.key == echoed.key
      && ours.value == echoed.value
      && ours.reference_sequence_number == echoed.reference_sequence_number
    ClaimsOperation(ours), ClaimsOperation(echoed) ->
      ours.key == echoed.key
      && ours.value == echoed.value
      && ours.reference_sequence_number == echoed.reference_sequence_number
    TaskManagerOperation(ours), TaskManagerOperation(echoed) ->
      same_task_manager_shape(ours, echoed)
    PactMapOperation(ours), PactMapOperation(echoed) ->
      same_pact_map_shape(ours, echoed)
    JsonOtOperation(ours), JsonOtOperation(echoed) ->
      ours.reference_sequence_number == echoed.reference_sequence_number
      && ours.components == echoed.components
    DirectoryOperation(ours, our_id), DirectoryOperation(echoed, echoed_id) ->
      our_id == echoed_id && same_directory_shape(ours, echoed)
    FifoWorkQueueOperation(ours), FifoWorkQueueOperation(echoed) ->
      same_fifo_work_queue_shape(ours, echoed)
    SequenceCrdtOperation(ours), SequenceCrdtOperation(echoed) ->
      same_sequence_crdt_shape(ours, echoed)
    RichTextOtOperation(ours), RichTextOtOperation(echoed) ->
      ours.reference_sequence_number == echoed.reference_sequence_number
      && ours.delta == echoed.delta
    TextCrdtOperation(ours), TextCrdtOperation(echoed) ->
      same_text_crdt_shape(ours, echoed)
    LwwMapOperation(_), _
    | LwwRegisterOperation(_), _
    | MapOperation(_), _
    | CounterOperation(_), _
    | PnCounterOperation(_), _
    | GCounterOperation(_), _
    | MvRegisterOperation(_), _
    | OrMapOperation(_), _
    | OrSetOperation(_), _
    | GSetOperation(_), _
    | TwoPSetOperation(_), _
    | RegisterMapOperation(_), _
    | ClaimsOperation(_), _
    | TaskManagerOperation(_), _
    | PactMapOperation(_), _
    | JsonOtOperation(_), _
    | DirectoryOperation(_, _), _
    | FifoWorkQueueOperation(_), _
    | SequenceCrdtOperation(_), _
    | RichTextOtOperation(_), _
    | TextCrdtOperation(_), _
    | TreeOperation(_), _
    -> False
  }
}

fn same_sequence_crdt_shape(
  ours: sequence_crdt_kernel.SequenceCrdtOperation,
  echoed: sequence_crdt_kernel.SequenceCrdtOperation,
) -> Bool {
  case ours, echoed {
    sequence_crdt_kernel.Insert(i, value, delta),
      sequence_crdt_kernel.Insert(i2, value2, delta2)
    ->
      i == i2
      && same_json_value(value, value2)
      && same_sequence_crdt_delta(delta, delta2)
    sequence_crdt_kernel.Delete(i, delta),
      sequence_crdt_kernel.Delete(i2, delta2)
    -> i == i2 && same_sequence_crdt_delta(delta, delta2)
    sequence_crdt_kernel.Move(from, to, delta),
      sequence_crdt_kernel.Move(from2, to2, delta2)
    -> from == from2 && to == to2 && same_sequence_crdt_delta(delta, delta2)
    sequence_crdt_kernel.Replace(i, value, delta),
      sequence_crdt_kernel.Replace(i2, value2, delta2)
    ->
      i == i2
      && same_json_value(value, value2)
      && same_sequence_crdt_delta(delta, delta2)
    sequence_crdt_kernel.Insert(_, _, _), _
    | sequence_crdt_kernel.Delete(_, _), _
    | sequence_crdt_kernel.Move(_, _, _), _
    | sequence_crdt_kernel.Replace(_, _, _), _
    -> False
  }
}

fn same_sequence_crdt_delta(
  ours: Sequence(Json),
  echoed: Sequence(Json),
) -> Bool {
  wire.json_semantically_equal(
    sequence.to_json(ours, fn(value) { value }),
    sequence.to_json(echoed, fn(value) { value }),
  )
}

/// Whether two text operations carry the same diagnostic shape, which is the
/// index intent and the value intent, *and* the same authoritative CRDT delta.
/// The behaviour is the same as in `same_sequence_crdt_shape`.
///
/// The diagnostic fields alone would let a corrupt or changed delta pass the
/// check on the FIFO ack matching. The comparison of the delta keeps that
/// detection. It also treats a delta from a correct reconnect and resubmit as
/// equal, because that delta encodes to the same canonical JSON.
fn same_text_crdt_shape(
  ours: text_crdt_kernel.TextCrdtOperation,
  echoed: text_crdt_kernel.TextCrdtOperation,
) -> Bool {
  case ours, echoed {
    text_crdt_kernel.Insert(i, value, delta),
      text_crdt_kernel.Insert(i2, value2, delta2)
    -> i == i2 && value == value2 && same_text_crdt_delta(delta, delta2)
    text_crdt_kernel.DeleteRange(s, e, delta),
      text_crdt_kernel.DeleteRange(s2, e2, delta2)
    -> s == s2 && e == e2 && same_text_crdt_delta(delta, delta2)
    text_crdt_kernel.ReplaceRange(s, e, value, delta),
      text_crdt_kernel.ReplaceRange(s2, e2, value2, delta2)
    ->
      s == s2
      && e == e2
      && value == value2
      && same_text_crdt_delta(delta, delta2)
    text_crdt_kernel.Append(value, delta),
      text_crdt_kernel.Append(value2, delta2)
    -> value == value2 && same_text_crdt_delta(delta, delta2)
    text_crdt_kernel.Insert(_, _, _), _
    | text_crdt_kernel.DeleteRange(_, _, _), _
    | text_crdt_kernel.ReplaceRange(_, _, _, _), _
    | text_crdt_kernel.Append(_, _), _
    -> False
  }
}

fn same_text_crdt_delta(ours: Text, echoed: Text) -> Bool {
  wire.json_semantically_equal(text.to_json(ours), text.to_json(echoed))
}

fn same_directory_shape(
  ours: directory_kernel.DirectoryOperation,
  echoed: directory_kernel.DirectoryOperation,
) -> Bool {
  case ours, echoed {
    directory_kernel.Set(p, k, _), directory_kernel.Set(p2, k2, _) ->
      p == p2 && k == k2
    directory_kernel.Delete(p, k), directory_kernel.Delete(p2, k2) ->
      p == p2 && k == k2
    directory_kernel.Clear(p), directory_kernel.Clear(p2) -> p == p2
    directory_kernel.CreateSubDirectory(p, n),
      directory_kernel.CreateSubDirectory(p2, n2)
    -> p == p2 && n == n2
    directory_kernel.DeleteSubDirectory(p, n),
      directory_kernel.DeleteSubDirectory(p2, n2)
    -> p == p2 && n == n2
    directory_kernel.Set(_, _, _), _
    | directory_kernel.Delete(_, _), _
    | directory_kernel.Clear(_), _
    | directory_kernel.CreateSubDirectory(_, _), _
    | directory_kernel.DeleteSubDirectory(_, _), _
    -> False
  }
}

fn same_map_shape(
  ours: map_kernel.MapOperation,
  echoed: map_kernel.MapOperation,
) -> Bool {
  case ours, echoed {
    map_kernel.Set(our_key, _), map_kernel.Set(echoed_key, _) ->
      our_key == echoed_key
    map_kernel.Delete(our_key), map_kernel.Delete(echoed_key) ->
      our_key == echoed_key
    map_kernel.Clear, map_kernel.Clear -> True
    map_kernel.Set(_, _), _ | map_kernel.Delete(_), _ | map_kernel.Clear, _ ->
      False
  }
}

fn same_or_map_shape(
  ours: or_map_kernel.OrMapOperation,
  echoed: or_map_kernel.OrMapOperation,
) -> Bool {
  case ours, echoed {
    or_map_kernel.Increment(our_key, our_amount, _),
      or_map_kernel.Increment(echoed_key, echoed_amount, _)
    -> our_key == echoed_key && our_amount == echoed_amount
    or_map_kernel.SetRegister(our_key, our_value, our_ts, _),
      or_map_kernel.SetRegister(echoed_key, echoed_value, echoed_ts, _)
    -> our_key == echoed_key && our_value == echoed_value && our_ts == echoed_ts
    or_map_kernel.SetMvRegister(our_key, our_value, _),
      or_map_kernel.SetMvRegister(echoed_key, echoed_value, _)
    -> our_key == echoed_key && our_value == echoed_value
    or_map_kernel.Remove(our_key, _), or_map_kernel.Remove(echoed_key, _) ->
      our_key == echoed_key
    or_map_kernel.AddMember(our_key, our_member, _),
      or_map_kernel.AddMember(echoed_key, echoed_member, _)
    | or_map_kernel.RemoveMember(our_key, our_member, _),
      or_map_kernel.RemoveMember(echoed_key, echoed_member, _)
    -> our_key == echoed_key && our_member == echoed_member
    or_map_kernel.Increment(_, _, _), _
    | or_map_kernel.SetRegister(_, _, _, _), _
    | or_map_kernel.SetMvRegister(_, _, _), _
    | or_map_kernel.Remove(_, _), _
    | or_map_kernel.AddMember(_, _, _), _
    | or_map_kernel.RemoveMember(_, _, _), _
    -> False
  }
}

fn same_or_set_shape(
  ours: or_set_kernel.OrSetOperation,
  echoed: or_set_kernel.OrSetOperation,
) -> Bool {
  case ours, echoed {
    or_set_kernel.Add(our_element, _), or_set_kernel.Add(echoed_element, _) ->
      our_element == echoed_element
    or_set_kernel.Remove(our_element, _),
      or_set_kernel.Remove(echoed_element, _)
    -> our_element == echoed_element
    or_set_kernel.Add(_, _), _ | or_set_kernel.Remove(_, _), _ -> False
  }
}

fn same_g_set_shape(
  ours: g_set_kernel.GSetOperation,
  echoed: g_set_kernel.GSetOperation,
) -> Bool {
  case ours, echoed {
    g_set_kernel.Add(our_element, _), g_set_kernel.Add(echoed_element, _) ->
      our_element == echoed_element
  }
}

fn same_two_p_set_shape(
  ours: two_p_set_kernel.TwoPSetOperation,
  echoed: two_p_set_kernel.TwoPSetOperation,
) -> Bool {
  case ours, echoed {
    two_p_set_kernel.Add(our_element, _),
      two_p_set_kernel.Add(echoed_element, _)
    -> our_element == echoed_element
    two_p_set_kernel.Remove(our_element, _),
      two_p_set_kernel.Remove(echoed_element, _)
    -> our_element == echoed_element
    two_p_set_kernel.Add(_, _), _ | two_p_set_kernel.Remove(_, _), _ -> False
  }
}

fn same_task_manager_shape(
  ours: task_manager_kernel.TaskManagerOperation,
  echoed: task_manager_kernel.TaskManagerOperation,
) -> Bool {
  case ours, echoed {
    task_manager_kernel.Volunteer(our_task),
      task_manager_kernel.Volunteer(echoed_task)
    -> our_task == echoed_task
    task_manager_kernel.Abandon(our_task),
      task_manager_kernel.Abandon(echoed_task)
    -> our_task == echoed_task
    task_manager_kernel.Complete(our_task),
      task_manager_kernel.Complete(echoed_task)
    -> our_task == echoed_task
    task_manager_kernel.Volunteer(_), _
    | task_manager_kernel.Abandon(_), _
    | task_manager_kernel.Complete(_), _
    -> False
  }
}

/// Whether the sequenced echo of a local attach carries the snapshot that this
/// client submitted. The function compares the values by structure, and not by
/// their bytes.
pub fn same_snapshot(ours: Snapshot, echoed: Snapshot) -> Bool {
  case ours, echoed {
    TreeSnapshot(ours), TreeSnapshot(echoed) ->
      tree_kernel.same_attach_snapshot(ours, echoed)
    MapSnapshot(ours), MapSnapshot(echoed) -> same_entries(ours, echoed)
    CounterSnapshot(ours), CounterSnapshot(echoed) -> ours == echoed
    PnCounterSnapshot(ours), PnCounterSnapshot(echoed) -> ours == echoed
    GCounterSnapshot(ours), GCounterSnapshot(echoed) -> ours == echoed
    MvRegisterSnapshot(ours), MvRegisterSnapshot(echoed) -> ours == echoed
    LwwRegisterSnapshot(ours), LwwRegisterSnapshot(echoed) -> ours == echoed
    LwwMapSnapshot(ours), LwwMapSnapshot(echoed) -> ours == echoed
    OrMapSnapshot(our_mode, ours), OrMapSnapshot(echoed_mode, echoed) ->
      our_mode == echoed_mode && ours == echoed
    OrSetSnapshot(ours), OrSetSnapshot(echoed) -> ours == echoed
    GSetSnapshot(ours), GSetSnapshot(echoed) -> ours == echoed
    TwoPSetSnapshot(ours), TwoPSetSnapshot(echoed) -> ours == echoed
    RegisterMapSnapshot(ours), RegisterMapSnapshot(echoed) -> ours == echoed
    ClaimsSnapshot(ours), ClaimsSnapshot(echoed) -> ours == echoed
    TaskManagerSnapshot(ours), TaskManagerSnapshot(echoed) -> ours == echoed
    PactMapSnapshot(ours), PactMapSnapshot(echoed) ->
      json.to_string(encode_pact_entries(ours))
      == json.to_string(encode_pact_entries(echoed))
    JsonOtSnapshot(ours), JsonOtSnapshot(echoed) -> ours == echoed
    JsonOtWindowSnapshot(ours), JsonOtWindowSnapshot(echoed) -> ours == echoed
    DirectorySnapshot(ours), DirectorySnapshot(echoed) ->
      json.to_string(encode_directory_summary(ours))
      == json.to_string(encode_directory_summary(echoed))
    FifoWorkQueueSnapshot(our_queue, our_jobs),
      FifoWorkQueueSnapshot(echoed_queue, echoed_jobs)
    ->
      json.to_string(encode_fifo_work_queue_snapshot(our_queue, our_jobs))
      == json.to_string(encode_fifo_work_queue_snapshot(
        echoed_queue,
        echoed_jobs,
      ))
    SequenceCrdtSummary(ours), SequenceCrdtSummary(echoed) ->
      same_json_value(
        sequence.to_json(ours, fn(value) { value }),
        sequence.to_json(echoed, fn(value) { value }),
      )
    RichTextOtSnapshot(ours), RichTextOtSnapshot(echoed) -> ours == echoed
    RichTextOtWindowSnapshot(ours), RichTextOtWindowSnapshot(echoed) ->
      ours == echoed
    TextCrdtSummary(ours), TextCrdtSummary(echoed) ->
      same_json_value(text.to_json(ours), text.to_json(echoed))
    LwwMapSnapshot(_), _
    | LwwRegisterSnapshot(_), _
    | MapSnapshot(_), _
    | CounterSnapshot(_), _
    | PnCounterSnapshot(_), _
    | GCounterSnapshot(_), _
    | MvRegisterSnapshot(_), _
    | OrMapSnapshot(_, _), _
    | OrSetSnapshot(_), _
    | GSetSnapshot(_), _
    | TwoPSetSnapshot(_), _
    | RegisterMapSnapshot(_), _
    | ClaimsSnapshot(_), _
    | TaskManagerSnapshot(_), _
    | PactMapSnapshot(_), _
    | JsonOtSnapshot(_), _
    | JsonOtWindowSnapshot(_), _
    | DirectorySnapshot(_), _
    | FifoWorkQueueSnapshot(_, _), _
    | SequenceCrdtSummary(_), _
    | RichTextOtSnapshot(_), _
    | RichTextOtWindowSnapshot(_), _
    | TextCrdtSummary(_), _
    | TreeSnapshot(_), _
    -> False
  }
}

fn same_entries(
  ours: List(#(String, Json)),
  echoed: List(#(String, Json)),
) -> Bool {
  case ours, echoed {
    [], [] -> True
    [our, ..our_rest], [echoed, ..echoed_rest] ->
      our.0 == echoed.0
      && same_json_value(our.1, echoed.1)
      && same_entries(our_rest, echoed_rest)
    _, _ -> False
  }
}

fn same_json_value(ours: Json, echoed: Json) -> Bool {
  wire.json_semantically_equal(ours, echoed)
}

/// The handle addresses that the current values of the channel reach, for the
/// order of the attach dependencies. A counter holds no handle.
pub fn handle_addresses(state: ChannelState) -> List(String) {
  handle_values(state)
  |> list.flat_map(handle.collect_handle_addresses)
  |> list.unique
}

pub fn routed_handle_addresses(
  state: ChannelState,
  context: String,
) -> Result(List(String), handle.HandleError) {
  case state {
    TreeState(tree) -> {
      use references <- result.try(
        tree_kernel.handle_references(tree)
        |> result.map_error(fn(_) {
          handle.InvalidHandle("invalid tree handle")
        }),
      )
      list.try_map(references, fn(reference) {
        handle.routed_address(handle.reference_to_json(reference), context)
      })
      |> result.map(list.unique)
    }
    _ ->
      handle_values(state)
      |> list.try_map(handle.collect_routed_addresses(_, context))
      |> result.map(fn(addresses) { list.flatten(addresses) |> list.unique })
  }
}

fn handle_values(state: ChannelState) -> List(Json) {
  case state {
    MapState(kernel) ->
      list.map(map_kernel.entries(kernel), fn(entry) { entry.1 })
    CounterState(_) -> []
    PnCounterState(_) -> []
    GCounterState(_) -> []
    MvRegisterState(_) -> []
    LwwRegisterState(_) -> []
    LwwMapState(_) -> []
    OrMapState(kernel) ->
      case or_map_kernel.mode(kernel) {
        or_map_kernel.TallyMode
        | or_map_kernel.OrSetMode
        | or_map_kernel.MvRegisterMode -> []
        or_map_kernel.RegisterMode ->
          list.filter_map(or_map_kernel.entries(kernel), fn(entry) {
            case entry.1 {
              or_map_kernel.Register(raw) ->
                json.parse(raw, wire.json_value_decoder())
                |> result.replace_error(Nil)
              or_map_kernel.Tally(_)
              | or_map_kernel.SetMembers(_)
              | or_map_kernel.MvRegister(_) -> Error(Nil)
            }
          })
      }
    OrSetState(_) -> []
    GSetState(_) -> []
    TwoPSetState(_) -> []
    RegisterMapState(kernel) ->
      list.flat_map(register_map_kernel.summary_registers(kernel), fn(entry) {
        let #(_, register_map_kernel.Register(atomic, versions)) = entry
        [atomic, ..versions]
        |> list.map(fn(version) { version.value })
      })
    ClaimsState(kernel) ->
      list.append(
        claims_kernel.summary_entries(kernel)
          |> list.map(fn(entry) { entry.1 }),
        claims_kernel.pending_values(kernel),
      )
    TaskManagerState(_) -> []
    JsonOtState(_) -> []
    PactMapState(_) -> []
    // Directory handle serialization/GC is out of scope (see the kernel plan);
    // the demo stores plain values, so no handle addresses to collect.
    DirectoryState(_) -> []
    FifoWorkQueueState(kernel) ->
      list.append(
        fifo_work_queue_kernel.summary_queue(kernel),
        list.map(fifo_work_queue_kernel.summary_jobs(kernel), fn(entry) {
          let #(_, fifo_work_queue_kernel.JobEntry(value, _)) = entry
          value
        }),
      )
    SequenceCrdtState(kernel) -> sequence_crdt_kernel.values(kernel)
    RichTextOtState(kernel) -> {
      let document = case rich_text_ot_kernel.view(kernel) {
        Ok(document) -> document
        Error(_) -> rich_text_ot_kernel.summary(kernel)
      }
      [rich_text_ot.document_to_json(document)]
    }
    // Text holds only graphemes, never nested DDS handles.
    TextCrdtState(_) -> []
    TreeState(_) -> []
  }
}

/// Encode the payload of a snapshot, whose shape depends on the channel type.
/// That payload is the `snapshot` field of the attach operation, and the `data`
/// field of the channel in the summary blob.
pub fn encode_snapshot(snapshot: Snapshot) -> Result(Json, ChannelError) {
  case snapshot {
    MapSnapshot(entries) -> Ok(wire.encode_entries(entries))
    CounterSnapshot(value) -> Ok(json.int(value))
    PnCounterSnapshot(state) -> Ok(pn_counter.to_json(state))
    GCounterSnapshot(state) -> Ok(g_counter.to_json(state))
    MvRegisterSnapshot(state) -> Ok(mv_register.to_json(state))
    LwwRegisterSnapshot(state) -> Ok(lww_register.to_json(state))
    LwwMapSnapshot(state) -> Ok(lww_map.to_json(state))
    OrMapSnapshot(_, state) -> Ok(or_map.to_json(state))
    OrSetSnapshot(state) -> Ok(or_set.to_json(state))
    GSetSnapshot(state) -> Ok(g_set.to_json(state))
    TwoPSetSnapshot(state) -> Ok(two_p_set.to_json(state))
    RegisterMapSnapshot(registers) -> Ok(encode_registers(registers))
    ClaimsSnapshot(entries) -> Ok(encode_claims(entries))
    TaskManagerSnapshot(queues) -> Ok(encode_task_queues(queues))
    PactMapSnapshot(entries) -> Ok(encode_pact_entries(entries))
    JsonOtSnapshot(document) -> Ok(json_ot.to_json(document))
    JsonOtWindowSnapshot(window) ->
      Ok(ot_client.encode_window(
        window,
        json_ot.to_json,
        json_ot.operation_to_json,
      ))
    DirectorySnapshot(summary) -> Ok(encode_directory_summary(summary))
    FifoWorkQueueSnapshot(queue, jobs) ->
      Ok(encode_fifo_work_queue_snapshot(queue, jobs))
    SequenceCrdtSummary(state) ->
      Ok(sequence.to_json(state, fn(value) { value }))
    RichTextOtSnapshot(document) -> Ok(rich_text_ot.document_to_json(document))
    RichTextOtWindowSnapshot(window) ->
      Ok(ot_client.encode_window(
        window,
        rich_text_ot.document_to_json,
        rich_text_ot.delta_to_json,
      ))
    TextCrdtSummary(state) -> Ok(text.to_json(state))
    TreeSnapshot(_) ->
      Error(MissingDocumentContext("tree snapshot requires document context"))
  }
}

/// The recursive JSON of a directory summary. Each node carries its ordered
/// storage entries, its create info, its creator ids, its detached flag, and
/// its named child directories, in directory order.
fn encode_directory_summary(
  summary: directory_kernel.DirectorySummary,
) -> Json {
  json.object([
    #("storage", wire.encode_entries(summary.storage)),
    #("create", encode_create_info(summary.create)),
    #("creators", json.array(summary.creators, json.int)),
    #("detachedCreated", json.bool(summary.detached_created)),
    #(
      "subdirs",
      json.array(summary.subdirectories, fn(entry) {
        json.object([
          #("name", json.string(entry.0)),
          #("dir", encode_directory_summary(entry.1)),
        ])
      }),
    ),
  ])
}

fn encode_create_info(create: directory_kernel.CreateInfo) -> Json {
  json.object([
    #("seq", json.int(create.sequence_number)),
    #("clientSeq", json.int(create.client_sequence_number)),
  ])
}

/// The decoder for a snapshot payload. The channel type selects it, and the
/// envelope that carries the payload names that type in a field.
pub fn snapshot_decoder(
  channel_type: ChannelType,
) -> Result(Decoder(Snapshot), ChannelError) {
  case channel_type {
    TreeChannel ->
      Error(MissingDocumentContext("tree snapshot requires document context"))
    MapChannel ->
      Ok(decode.list(wire.entry_decoder()) |> decode.map(MapSnapshot))
    CounterChannel -> Ok(decode.int |> decode.map(CounterSnapshot))
    PnCounterChannel -> Ok(pn_counter_snapshot_decoder())
    GCounterChannel -> Ok(g_counter_snapshot_decoder())
    MvRegisterChannel -> Ok(mv_register_snapshot_decoder())
    LwwRegisterChannel ->
      Ok(lww_register_decoder() |> decode.map(LwwRegisterSnapshot))
    LwwMapChannel -> Ok(lww_map_kernel.decoder() |> decode.map(LwwMapSnapshot))
    OrMapChannel -> Ok(or_map_snapshot_decoder())
    OrSetChannel -> Ok(or_set_snapshot_decoder())
    GSetChannel -> Ok(g_set_snapshot_decoder())
    TwoPSetChannel -> Ok(two_p_set_snapshot_decoder())
    RegisterMapChannel ->
      Ok(
        decode.list(register_entry_decoder())
        |> decode.map(RegisterMapSnapshot),
      )
    ClaimsChannel ->
      Ok(decode.list(claim_entry_decoder()) |> decode.map(ClaimsSnapshot))
    TaskManagerChannel ->
      Ok(decode.list(task_queue_decoder()) |> decode.map(TaskManagerSnapshot))
    PactMapChannel ->
      Ok(decode.list(pact_entry_decoder()) |> decode.map(PactMapSnapshot))
    JsonOtChannel -> Ok(json_ot.decoder() |> decode.map(JsonOtSnapshot))
    DirectoryChannel ->
      Ok(directory_summary_decoder() |> decode.map(DirectorySnapshot))
    FifoWorkQueueChannel -> Ok(fifo_work_queue_snapshot_decoder())
    SequenceCrdtChannel -> Ok(sequence_crdt_summary_decoder())
    RichTextOtChannel -> Ok(rich_text_ot_snapshot_decoder())
    TextCrdtChannel -> Ok(text_crdt_summary_decoder())
  }
}

pub fn snapshot_decoder_version(
  kind: ChannelType,
  version: String,
) -> Result(Decoder(Snapshot), ChannelError) {
  case kind, version {
    JsonOtChannel, "2" ->
      Ok(
        ot_client.window_decoder(json_ot.decoder(), json_ot.operation_decoder())
        |> decode.map(JsonOtWindowSnapshot),
      )
    RichTextOtChannel, "2" ->
      Ok(
        ot_client.window_decoder(
          rich_text_document_decoder(),
          rich_text_delta_decoder(),
        )
        |> decode.map(RichTextOtWindowSnapshot),
      )
    JsonOtChannel, "1" | RichTextOtChannel, "1" -> snapshot_decoder(kind)
    JsonOtChannel, _ | RichTextOtChannel, _ ->
      Error(UnsupportedOtWindow("unsupported OT snapshot format"))
    _, _ -> snapshot_decoder(kind)
  }
}

fn rich_text_document_decoder() -> Decoder(rich_text_ot.Document) {
  use value <- decode.then(json_ot.decoder())
  case rich_text_ot.document_from_json(value) {
    Ok(document) -> decode.success(document)
    Error(_) ->
      decode.failure(rich_text_ot.empty_document(), "rich-text document")
  }
}

fn rich_text_delta_decoder() -> Decoder(rich_text_ot.Delta) {
  use value <- decode.then(json_ot.decoder())
  case rich_text_ot.delta_from_json(value) {
    Ok(delta) -> decode.success(delta)
    Error(_) ->
      decode.failure(rich_text_ot.empty_delta(), "rich-text operation")
  }
}

fn rich_text_ot_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(json_ot.decoder())
  case rich_text_ot.document_from_json(value) {
    Ok(document) -> decode.success(RichTextOtSnapshot(document))
    Error(_) -> decode.failure(MapSnapshot([]), "RichTextOtSnapshot")
  }
}

fn sequence_crdt_summary_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case sequence.from_json(encoded, wire.json_value_decoder()) {
    Ok(state) -> decode.success(SequenceCrdtSummary(state))
    Error(_) -> decode.failure(MapSnapshot([]), "SequenceCrdtSummary")
  }
}

fn text_crdt_summary_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case text.from_json(encoded) {
    Ok(state) -> decode.success(TextCrdtSummary(state))
    Error(_) -> decode.failure(MapSnapshot([]), "TextCrdtSummary")
  }
}

fn directory_summary_decoder() -> Decoder(directory_kernel.DirectorySummary) {
  use storage <- decode.field("storage", decode.list(wire.entry_decoder()))
  use create <- decode.field("create", create_info_decoder())
  use creators <- decode.field("creators", decode.list(decode.int))
  use detached_created <- decode.field("detachedCreated", decode.bool)
  use subdirectories <- decode.field(
    "subdirs",
    decode.list(directory_subdirectory_decoder()),
  )
  decode.success(directory_kernel.DirectorySummary(
    storage: storage,
    create: create,
    creators: creators,
    detached_created: detached_created,
    subdirectories: subdirectories,
  ))
}

fn directory_subdirectory_decoder() -> Decoder(
  #(String, directory_kernel.DirectorySummary),
) {
  use name <- decode.field("name", decode.string)
  use directory <- decode.field(
    "dir",
    decode.recursive(directory_summary_decoder),
  )
  decode.success(#(name, directory))
}

fn create_info_decoder() -> Decoder(directory_kernel.CreateInfo) {
  use sequence_number <- decode.field("seq", decode.int)
  use client_sequence_number <- decode.field("clientSeq", decode.int)
  decode.success(directory_kernel.CreateInfo(
    sequence_number: sequence_number,
    client_sequence_number: client_sequence_number,
  ))
}

fn encode_task_queues(queues: List(#(String, List(Int)))) -> Json {
  json.array(queues, fn(entry) {
    let #(task_id, queue) = entry
    json.object([
      #("taskId", json.string(task_id)),
      #("queue", json.array(queue, json.int)),
    ])
  })
}

fn task_queue_decoder() -> Decoder(#(String, List(Int))) {
  use task_id <- decode.field("taskId", decode.string)
  use queue <- decode.field("queue", decode.list(decode.int))
  decode.success(#(task_id, queue))
}

fn same_pact_map_shape(
  ours: pact_map_kernel.PactMapOperation,
  echoed: pact_map_kernel.PactMapOperation,
) -> Bool {
  case ours, echoed {
    pact_map_kernel.Set(our_key, our_value, our_reference),
      pact_map_kernel.Set(echoed_key, echoed_value, echoed_reference)
    ->
      our_key == echoed_key
      && same_optional_json(our_value, echoed_value)
      && our_reference == echoed_reference
    pact_map_kernel.Accept(our_key), pact_map_kernel.Accept(echoed_key) ->
      our_key == echoed_key
    pact_map_kernel.Set(_, _, _), _ | pact_map_kernel.Accept(_), _ -> False
  }
}

fn same_optional_json(a: Option(Json), b: Option(Json)) -> Bool {
  json.to_string(encode_optional_value(a))
  == json.to_string(encode_optional_value(b))
}

fn same_fifo_work_queue_shape(
  ours: fifo_work_queue_kernel.FifoWorkQueueOperation,
  echoed: fifo_work_queue_kernel.FifoWorkQueueOperation,
) -> Bool {
  case ours, echoed {
    fifo_work_queue_kernel.Add(our_value),
      fifo_work_queue_kernel.Add(echoed_value)
    -> same_json_value(our_value, echoed_value)
    fifo_work_queue_kernel.Acquire(our_id),
      fifo_work_queue_kernel.Acquire(echoed_id)
    -> our_id == echoed_id
    fifo_work_queue_kernel.Complete(our_id),
      fifo_work_queue_kernel.Complete(echoed_id)
    -> our_id == echoed_id
    fifo_work_queue_kernel.Release(our_id),
      fifo_work_queue_kernel.Release(echoed_id)
    -> our_id == echoed_id
    fifo_work_queue_kernel.Add(_), _
    | fifo_work_queue_kernel.Acquire(_), _
    | fifo_work_queue_kernel.Complete(_), _
    | fifo_work_queue_kernel.Release(_), _
    -> False
  }
}

fn encode_pact_entries(entries: List(#(String, pact_map_kernel.Pact))) -> Json {
  json.array(entries, fn(entry) {
    let #(key, pact) = entry
    json.object([#("key", json.string(key)), #("pact", encode_pact(pact))])
  })
}

fn encode_pact(pact: pact_map_kernel.Pact) -> Json {
  let pact_map_kernel.Pact(accepted, pending) = pact
  json.object([
    #("accepted", case accepted {
      Some(pact_map_kernel.Accepted(value, sequence_number)) ->
        json.object([
          #("value", encode_optional_value(value)),
          #("sequenceNumber", json.int(sequence_number)),
        ])
      None -> json.null()
    }),
    #("pending", case pending {
      Some(pact_map_kernel.Pending(value, signoffs)) ->
        json.object([
          #("value", encode_optional_value(value)),
          #("expectedSignoffs", json.array(signoffs, json.int)),
        ])
      None -> json.null()
    }),
  ])
}

/// A PactMap value is an `Option(Json)` value. `None` is a true tombstone,
/// which is not the same as `Some(null)`. It thus gets its own `Absent` wire
/// tag, and not a JSON `null`.
fn encode_optional_value(value: Option(Json)) -> Json {
  case value {
    Some(inner) ->
      json.object([#("type", json.string("Plain")), #("value", inner)])
    None -> json.object([#("type", json.string("Absent"))])
  }
}

fn pact_entry_decoder() -> Decoder(#(String, pact_map_kernel.Pact)) {
  use key <- decode.field("key", decode.string)
  use pact <- decode.field("pact", pact_decoder())
  decode.success(#(key, pact))
}

fn pact_decoder() -> Decoder(pact_map_kernel.Pact) {
  use accepted <- decode.field("accepted", decode.optional(accepted_decoder()))
  use pending <- decode.field("pending", decode.optional(pending_decoder()))
  decode.success(pact_map_kernel.Pact(accepted, pending))
}

fn accepted_decoder() -> Decoder(pact_map_kernel.Accepted) {
  use value <- decode.field("value", optional_value_decoder())
  use sequence_number <- decode.field("sequenceNumber", decode.int)
  decode.success(pact_map_kernel.Accepted(value, sequence_number))
}

fn pending_decoder() -> Decoder(pact_map_kernel.Pending) {
  use value <- decode.field("value", optional_value_decoder())
  use signoffs <- decode.field("expectedSignoffs", decode.list(decode.int))
  decode.success(pact_map_kernel.Pending(value, signoffs))
}

fn optional_value_decoder() -> Decoder(Option(Json)) {
  use value_type <- decode.field("type", decode.string)
  case value_type {
    "Plain" ->
      decode.field("value", wire.json_value_decoder(), fn(inner) {
        decode.success(Some(inner))
      })
    "Absent" -> decode.success(None)
    _ -> decode.failure(None, "PactValue")
  }
}

/// `{queue: [value...], jobs: [{acquireId, value, owner}]}`. `owner` is an
/// integer client id, or `null` for a job that a local client acquired while
/// the collection was unattached.
fn encode_fifo_work_queue_snapshot(
  queue: List(Json),
  jobs: List(#(String, fifo_work_queue_kernel.JobEntry)),
) -> Json {
  json.object([
    #("queue", json.preprocessed_array(queue)),
    #(
      "jobs",
      json.array(jobs, fn(entry) {
        let #(acquire_id, fifo_work_queue_kernel.JobEntry(value, owner)) = entry
        json.object([
          #("acquireId", json.string(acquire_id)),
          #("value", value),
          #("owner", case owner {
            Some(id) -> json.int(id)
            None -> json.null()
          }),
        ])
      }),
    ),
  ])
}

fn fifo_work_queue_snapshot_decoder() -> Decoder(Snapshot) {
  use queue <- decode.field("queue", decode.list(wire.json_value_decoder()))
  use jobs <- decode.field("jobs", decode.list(fifo_work_queue_job_decoder()))
  decode.success(FifoWorkQueueSnapshot(queue, jobs))
}

fn fifo_work_queue_job_decoder() -> Decoder(
  #(String, fifo_work_queue_kernel.JobEntry),
) {
  use acquire_id <- decode.field("acquireId", decode.string)
  use value <- decode.field("value", wire.json_value_decoder())
  use owner <- decode.field("owner", decode.optional(decode.int))
  decode.success(#(acquire_id, fifo_work_queue_kernel.JobEntry(value, owner)))
}

fn encode_registers(
  registers: List(#(String, register_map_kernel.Register)),
) -> Json {
  json.array(registers, fn(entry) {
    let #(key, register_map_kernel.Register(atomic, versions)) = entry
    json.object([
      #("key", json.string(key)),
      #("atomic", encode_versioned(atomic)),
      #("versions", json.array(versions, encode_versioned)),
    ])
  })
}

fn encode_claims(entries: List(#(String, Json, Int))) -> Json {
  json.array(entries, fn(entry) {
    let #(key, value, sequence_number) = entry
    json.object([
      #("key", json.string(key)),
      #("value", value),
      #("sequenceNumber", json.int(sequence_number)),
    ])
  })
}

fn claim_entry_decoder() -> Decoder(#(String, Json, Int)) {
  use key <- decode.field("key", decode.string)
  use value <- decode.field("value", wire.json_value_decoder())
  use sequence_number <- decode.field("sequenceNumber", decode.int)
  decode.success(#(key, value, sequence_number))
}

fn encode_versioned(version: register_map_kernel.VersionedValue) -> Json {
  json.object([
    #("value", version.value),
    #("sequenceNumber", json.int(version.sequence_number)),
  ])
}

fn register_entry_decoder() -> Decoder(#(String, register_map_kernel.Register)) {
  use key <- decode.field("key", decode.string)
  use atomic <- decode.field("atomic", versioned_decoder())
  use versions <- decode.field("versions", decode.list(versioned_decoder()))
  decode.success(#(key, register_map_kernel.Register(atomic, versions)))
}

fn versioned_decoder() -> Decoder(register_map_kernel.VersionedValue) {
  use value <- decode.field("value", wire.json_value_decoder())
  use sequence_number <- decode.field("sequenceNumber", decode.int)
  decode.success(register_map_kernel.VersionedValue(value, sequence_number))
}

fn or_map_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  use author <- decode.then(
    case
      json.parse(encoded, decode.at(["state", "replica_id"], decode.string))
    {
      Ok(author) -> decode.success(author)
      Error(_) -> decode.failure("", "ORMapSnapshot")
    },
  )
  case or_map_kernel.from_summary(encoded, replica_id.new(author)) {
    Ok(kernel) ->
      decode.success(OrMapSnapshot(
        or_map_kernel.mode(kernel),
        or_map_kernel.sequenced(kernel),
      ))
    Error(_) -> decode.failure(MapSnapshot([]), "ORMapSnapshot")
  }
}

fn or_set_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case or_set.from_json(encoded) {
    Ok(state) -> decode.success(OrSetSnapshot(state))
    Error(_) -> decode.failure(MapSnapshot([]), "ORSetSnapshot")
  }
}

fn pn_counter_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case pn_counter.from_json(encoded) {
    Ok(state) -> decode.success(PnCounterSnapshot(state))
    Error(_) -> decode.failure(MapSnapshot([]), "PnCounterSnapshot")
  }
}

fn g_counter_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case g_counter.from_json(encoded) {
    Ok(state) -> decode.success(GCounterSnapshot(state))
    Error(_) -> decode.failure(MapSnapshot([]), "GCounterSnapshot")
  }
}

fn mv_register_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  case mv_register_kernel.decode_crdt(json.to_string(value)) {
    Ok(state) -> decode.success(MvRegisterSnapshot(state))
    Error(_) -> decode.failure(MapSnapshot([]), "MvRegisterSnapshot")
  }
}

/// Decode the current register envelope without Lattice's legacy author
/// default. Only the empty bottom state may have an empty author.
pub fn lww_register_decoder() -> Decoder(LWWRegister(String)) {
  use tag <- decode.field("type", decode.string)
  use version <- decode.field("v", decode.int)
  use value <- decode.then(decode.at(["state", "value"], decode.string))
  use timestamp <- decode.then(decode.at(["state", "timestamp"], decode.int))
  use author <- decode.then(decode.at(["state", "replica_id"], decode.string))
  let valid =
    tag == "lww_register"
    && version == 2
    && timestamp >= 0
    && timestamp <= lww_clock.max_safe_timestamp
    && { author != "" || { value == "" && timestamp == 0 } }
  case valid {
    True ->
      decode.success(lww_register.new(value, timestamp, replica_id.new(author)))
    False ->
      decode.failure(
        lww_register.new("", 0, replica_id.new("")),
        "version 2 LWW register with a safe timestamp and winner author",
      )
  }
}

fn g_set_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case g_set.from_json(encoded) {
    Ok(state) -> decode.success(GSetSnapshot(state))
    Error(_) -> decode.failure(MapSnapshot([]), "GSetSnapshot")
  }
}

fn two_p_set_snapshot_decoder() -> Decoder(Snapshot) {
  use value <- decode.then(wire.json_value_decoder())
  let encoded = json.to_string(value)
  case two_p_set.from_json(encoded) {
    Ok(state) -> decode.success(TwoPSetSnapshot(state))
    Error(_) -> decode.failure(MapSnapshot([]), "TwoPSetSnapshot")
  }
}
