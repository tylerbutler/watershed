//// Pure per-connection state machine, driven by the runtime actor.
////
//// This module owns the client half of the sequencing discipline of spillway.
//// The CSN increases on each connection and never repeats. The RSN is the last
//// sequence number that the client saw. The SN removes a duplicate. The acks
//// match in FIFO order. The local state is optimistic, for an attached channel
//// and for a detached one.
////
//// The kernel state, the operations, and the events of the map, the counter,
//// the OR-map, the registers, and the claims all pass through the closed sums
//// in `watershed/channel`. The sequencing discipline itself does not know the
//// kernels.

import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string

import spillway/message.{type ConnectedMessage, ConnectedMessage}
import spillway/types.{type SequencedDocumentMessage}

import watershed/channel.{
  type ChannelEvent, type ChannelState, type Resolution, type Snapshot,
  SequencedMeta,
}
import watershed/claims_kernel
import watershed/client_id
import watershed/container
import watershed/counter_kernel
import watershed/directory_kernel
import watershed/fifo_work_queue_kernel
import watershed/fluid_ids
import watershed/g_counter_kernel
import watershed/g_set_kernel
import watershed/handle
import watershed/json_ot
import watershed/json_ot_kernel
import watershed/lww_map_kernel
import watershed/lww_register_kernel
import watershed/map_kernel
import watershed/mv_register_kernel
import watershed/or_map_kernel
import watershed/or_set_kernel
import watershed/pact_map_kernel
import watershed/pn_counter_kernel
import watershed/register_map_kernel
import watershed/rich_text_ot
import watershed/rich_text_ot_kernel
import watershed/sequence_crdt_kernel
import watershed/summary_policy.{type Policy}
import watershed/task_manager_kernel
import watershed/text_crdt_kernel
import watershed/tree/branch as tree_branch
import watershed/tree/change as tree_change
import watershed/tree/codec as tree_codec
import watershed/tree/error as tree_error
import watershed/tree/forest
import watershed/tree/history
import watershed/tree/live_anchor
import watershed/tree/live_types as tree_live
import watershed/tree/node
import watershed/tree/runtime as tree_runtime
import watershed/tree/schema as tree_schema
import watershed/tree/shared_change
import watershed/tree/types as tree_types
import watershed/tree_kernel
import watershed/two_p_set_kernel
import watershed/wire
import watershed/wire/fluid_container
import watershed/wire/fluid_document
import watershed/wire/fluid_inbound
import watershed/wire/fluid_summary
import watershed/wire/op as wire_op
import watershed/wire/summary as wire_summary
import watershed/wire/summary_blob.{type SummaryBlob}

const root_address = "watershed/root"

const graph_datastore_type = "org.watershed.shared-tree.m7.graph"

/// Where the core reads its operations from now. A replay reads a complete,
/// ordered log, so it needs none of the protections that guard the live lane.
/// The position is one value, and not a flag, because the two positions name
/// two different behaviours.
pub type IngestPosition {
  /// The core folds historical messages at a past sequence point.
  Replaying
  /// The core reads the live lane at the newest sequence point.
  Live
}

pub type Core {
  Core(
    client_id: String,
    routing: Routing,
    compressor: Option(fluid_ids.Compressor),
    tree_checkouts: Dict(String, tree_branch.Forest),
    live_anchors: live_anchor.Registry,
    live_views: Dict(
      tree_live.ViewToken,
      #(String, tree_types.CheckoutSelector, tree_schema.ViewSchema),
    ),
    live_namespace: Option(String),
    tree_publication_scopes: Dict(
      String,
      List(#(fluid_ids.StableId, List(tree_types.CheckoutSelector))),
    ),
    active_tree_transaction: Option(
      #(
        String,
        tree_types.CheckoutSelector,
        tree_schema.ViewSchema,
        tree_branch.BranchTransaction,
      ),
    ),
    active_tree_transaction_checkouts: Option(Dict(String, tree_branch.Forest)),
    persistence: Option(fluid_document.DocumentSummary),
    minimum_sequence_number: Int,
    channels: Dict(String, ChannelState),
    channel_order: List(String),
    detached: Dict(String, ChannelState),
    local_datastores: Dict(String, LocalDatastore),
    /// Aliases claimed by this runtime, including pending claims.
    alias_claims: Dict(String, String),
    bindings: Dict(String, List(handle.Reference)),
    prepared_attachments: List(fluid_container.MessageKind),
    next_client_sequence_number: Int,
    last_seen_sequence_number: Int,
    inbound: fluid_inbound.State,
    in_flight: List(InFlight),
    out_of_order: List(wire.SequencedEnvelope),
    reconnect_barrier: Option(ReconnectBarrier),
    recovery_replay: Option(RecoveryReplay),
    /// The connected roster, as the integer ids that the kernels use to
    /// tie-break. The `initialClients` field of the handshake fills it, and the
    /// sequenced `"join"` and `"leave"` system messages maintain it. Every
    /// replica thus derives the same membership at the same sequence point.
    ///
    /// The quorum of a consensus kernel comes from this roster. `pact_map`
    /// freezes a signoff list from it at the sequence point, and it accepts
    /// only after that list becomes empty. A roster that reports too few
    /// clients thus produces a pact that accepts, and the missing members never
    /// agreed.
    members: Set(Int),
    /// The roster that the current handshake reported. The core moves it into
    /// `members` when the replay completes.
    ///
    /// The core keeps it separate, and it does not apply it immediately,
    /// because that roster describes the room *now*, and a replay is about the
    /// room at an earlier time. To apply it at the hand-off is still correct.
    /// After the log ends, the client is live, and the handshake is a better
    /// record of the room than a checkpoint with whatever history the server
    /// served.
    live_members: Set(Int),
    /// The value is `True` while the core replays the historical messages, and
    /// `False` after the core is live.
    ///
    /// This flag controls the protections in `quorum_of`. Those protections
    /// exist for one hazard, and that hazard occurs on the live path only: a
    /// `join` message that the client loses, or that arrives after the
    /// operation that follows it. A replay reads a complete, ordered log, so
    /// nothing can be absent. To apply those protections during a replay is
    /// incorrect. To add *self* to the quorum of an operation that sequenced
    /// before this client joined puts the client in a room that it was not in.
    ingest: IngestPosition,
    /// The proposal sequence number of the newest published checkpoint that
    /// this client knows. Floodgate reports it in the bootstrap context and in
    /// each summary acknowledgement. A proposal or rejection does not change
    /// it. The value is zero before the first published summary.
    last_summary_sequence_number: Int,
    /// The commit SHA of the newest published summary that this client knows.
    summary_head: Option(String),
    /// A buffer for each channel, which holds the *owed* follow-up operations
    /// that a kernel released while it applied a sequenced operation. One
    /// example is a consensus `Accept` operation in reaction to a `Set`
    /// operation from a peer. `collect_released_operations` empties this buffer
    /// after each sequenced batch. That function gives each operation a new CSN
    /// and an in-flight entry, and it gives the operation to the actor loop to
    /// submit. The buffer works for every kernel: any branch of
    /// `channel.apply_remote` can add to it, by returning owed operations.
    owed: Dict(String, List(channel.ChannelOperation)),
  )
}

pub type RecoveryReplay {
  RecoveryReplay(sequenced: Core, authoring_points: Dict(Int, Core))
}

pub type LocalDatastore {
  LocalDatastore(package_path: List(String), entry_point_channel_id: String)
}

pub opaque type ReconnectBarrier {
  ReconnectBarrier(previous_clients: List(String), new_joined: Bool)
}

pub type ConnectionObservation {
  ConnectionObservation(
    phase: String,
    client_id: Option(String),
    sequence_number: Option(Int),
    in_flight_count: Int,
    pending_tree_count: Int,
    synced: Bool,
    error: Option(String),
  )
}

pub type TreeRetainedSnapshot {
  TreeRetainedSnapshot(
    snapshot: tree_kernel.TreeSnapshot,
    compressor: Option(fluid_ids.Compressor),
  )
}

pub type ScopedTreeEvent =
  #(String, tree_types.CheckoutSelector, ChannelEvent)

pub type TreeBranchStatus {
  DocumentBranch
  BranchValid
  BranchDisposed
}

pub fn connection_observation(
  core: Option(Core),
  phase: String,
  error: Option(String),
) -> ConnectionObservation {
  case core {
    None -> ConnectionObservation(phase, None, None, 0, 0, False, error)
    Some(core) -> {
      let pending =
        core.channels
        |> dict.values
        |> list.fold(0, fn(count, state) {
          case state {
            channel.TreeState(tree) ->
              count + list.length(tree_kernel.history_view(tree).pending)
            _ -> count
          }
        })
      ConnectionObservation(
        phase,
        Some(core.client_id),
        Some(core.last_seen_sequence_number),
        list.length(core.in_flight),
        pending,
        phase == "ready"
          && is_synced(core)
          && pending == 0
          && core.out_of_order == []
          && core.reconnect_barrier == None,
        error,
      )
    }
  }
}

pub type InFlight {
  InFlightBatch(
    client_id: String,
    client_sequence_number: Int,
    reference_sequence_number: Int,
    grouped: Bool,
    batch_id: Option(String),
    items: List(fluid_container.MessageKind),
    pending: List(InFlight),
  )
  InFlightOperation(
    client_id: String,
    client_sequence_number: Int,
    address: String,
    operation: channel.ChannelOperation,
    meta: channel.LocalOperationMeta,
  )
  InFlightAttach(
    client_id: String,
    client_sequence_number: Int,
    address: String,
    snapshot: Snapshot,
  )
}

pub type CoreError {
  ContainerOperationFailed(error: fluid_container.ContainerError)
  InboundFailed(
    client_id: Option(String),
    sequence_number: Int,
    error: fluid_inbound.Error,
  )
  ChannelBoundaryFailed(error: channel.ChannelError)
  BadBootstrapSeed(detail: String)
  AckMismatch(detail: String)
  BadOperationContents(sequence_number: Int)
  UnsupportedJsonOtHistory(
    address: String,
    sequence_number: Int,
    instruction: String,
  )
  UnsupportedJsonOtSubmission(address: String, instruction: String)
  HistoryGap(detail: String)
  UnknownChannel(address: String, sequence_number: Int)
  DuplicateAttach(address: String, sequence_number: Int)
  /// A local edit used an operation of one channel type on a channel of
  /// another type, for example a `set` on a counter. This is incorrect use of
  /// the API, and the caller can retry. The document is not corrupt.
  WrongChannelType(
    address: String,
    expected: channel.ChannelType,
    actual: channel.ChannelType,
  )
  OrMapModeMismatch(address: String, detail: String)
  OrMapOperationFailed(address: String, detail: String)
  TaskNotAssigned(address: String, task_id: String)
  /// The kernel refused a directory edit, because the path is unknown or the
  /// subdirectory name is invalid. This is incorrect use of the API, and the
  /// caller can retry. The document is not corrupt.
  DirectoryOperationFailed(address: String, detail: String)
  SequenceCrdtOperationFailed(address: String, detail: String)
  /// The kernel refused a local grow-only counter edit, because the amount is
  /// negative. This is incorrect use of the API, and the caller can retry. The
  /// document is not corrupt, and no operation goes out.
  GCounterOperationFailed(address: String, detail: String)
  LwwRegisterOperationFailed(address: String, detail: String)
  LwwMapOperationFailed(address: String, detail: String)
  /// The kernel refused a local text edit, because the insert index is out of
  /// bounds, or the delete range or replace range is invalid. This is
  /// incorrect use of the API, and the caller can retry. The document is not
  /// corrupt. A valid empty edit never reaches this path. The kernel reports
  /// such an edit as a success that changes nothing. See `text_crdt_kernel`.
  TextCrdtOperationFailed(address: String, detail: String)
  TreeOperationFailed(address: String, error: tree_types.TreeError)
  EmptyTreeEditBatch
  /// A channel snapshot in the summary does not describe a channel that this
  /// client can build. The document cannot start from that summary.
  BadSummaryChannel(address: String, detail: String)
}

pub type Bootstrapped {
  Complete(core: Core)
  MissingPrefix(core: Core, checkpoint: Int, from: Int, to: Int)
}

pub type RuntimeEvent {
  AliasSettled(
    data_store_id: String,
    alias: String,
    outcome: container.AliasResult,
  )
  SummaryProposalSequenced(
    client_id: Option(String),
    client_sequence_number: Int,
    sequence_number: Int,
  )
  SummaryPublished(proposal_sequence_number: Int, version_id: String)
  SummaryRejected(proposal_sequence_number: Int, reason: String)
}

pub type Ingested {
  Ingested(
    events: List(#(String, ChannelEvent)),
    resolutions: List(#(String, Resolution)),
    runtime_events: List(RuntimeEvent),
    request_operations_from: Option(Int),
    /// The operations that a one-operation-in-flight kernel, which is json0,
    /// released onto the wire while the runtime acked its own operation. The
    /// actor loop must submit them.
    outbound: List(wire.OutboundOperation),
  )
}

pub type Summary {
  Summary(
    sequence_number: Int,
    channels: List(#(String, Snapshot)),
    /// The connected roster at `sequence_number`, as kernel-side integer ids.
    ///
    /// Membership is checkpoint state, the same as a kernel snapshot, because
    /// the consensus kernels read it. A `PactMap` freezes a signoff list from
    /// it, and `TaskManager` checks the authorship of a volunteer against it.
    /// To replay an operation thus needs the roster *at the sequence point of
    /// that operation*. The core can rebuild that roster only from the roster
    /// of the checkpoint, advanced by the replayed `join` and `leave` messages.
    ///
    /// An empty list is correct for a replay of a document from its start,
    /// because no client had joined at sequence number zero. For a real
    /// checkpoint the value comes from the `members` field of the version 4
    /// summary blob, which the summarizing client captured with the
    /// snapshots.
    members: List(Int),
  )
}

pub type SeedProfile {
  NativeMapSeed
  RoutedSeed
}

pub type DatastoreSeed {
  DatastoreSeed(id: String, package_path: List(String))
}

pub type ChannelSeed {
  ChannelSeed(
    route: fluid_container.Route,
    attributes: Json,
    snapshot: Snapshot,
  )
}

pub type TreeViewSeed {
  TreeViewSeed(
    route: fluid_container.Route,
    view_id: fluid_ids.StableId,
    view: tree_schema.ViewSchema,
  )
}

pub type BootstrapSeedInput {
  BootstrapSeedInput(
    profile: SeedProfile,
    sequence_number: Int,
    minimum_sequence_number: Int,
    members: List(Int),
    datastores: List(DatastoreSeed),
    aliases: List(#(String, String)),
    channels: List(ChannelSeed),
    bootstrap_map: fluid_container.Route,
    compressor: Option(fluid_ids.Compressor),
    tree_views: List(TreeViewSeed),
  )
}

pub opaque type BootstrapSeed {
  BootstrapSeed(
    input: BootstrapSeedInput,
    summary_view_id: Option(fluid_ids.StableId),
  )
}

pub fn seed_has_tree(seed: BootstrapSeed) -> Bool {
  let BootstrapSeed(input, _) = seed
  list.any(input.channels, fn(entry) {
    channel.snapshot_type(entry.snapshot) == channel.TreeChannel
  })
}

/// Assign one document session to a summary seed. A saved local session stays
/// unchanged so its pending IDs keep their original identity.
pub fn prepare_seed(
  seed: BootstrapSeed,
  new_session: fn() -> String,
) -> Result(BootstrapSeed, CoreError) {
  let BootstrapSeed(input, summary_view_id) = seed
  case input.compressor {
    Some(compressor) ->
      case fluid_ids.has_local_state(compressor) {
        True -> Ok(seed)
        False -> {
          use session <- result.try(
            fluid_ids.session_id(new_session())
            |> result.map_error(fn(error) {
              BadBootstrapSeed(string.inspect(error))
            }),
          )
          use saved <- result.try(
            fluid_ids.serialize(compressor, False)
            |> result.map_error(fn(error) {
              BadBootstrapSeed(string.inspect(error))
            }),
          )
          use compressor <- result.try(
            fluid_ids.deserialize(saved, session)
            |> result.map_error(fn(error) {
              BadBootstrapSeed(string.inspect(error))
            }),
          )
          bootstrap_seed_with_view_id(
            BootstrapSeedInput(..input, compressor: Some(compressor)),
            summary_view_id,
          )
        }
      }
    None -> Ok(seed)
  }
}

pub type Routing {
  Routing(
    profile: SeedProfile,
    datastores: Dict(String, List(String)),
    aliases: Dict(String, String),
    channel_attributes: Dict(String, Json),
    bootstrap_map: fluid_container.Route,
  )
}

pub fn bootstrap_seed(
  input: BootstrapSeedInput,
) -> Result(BootstrapSeed, CoreError) {
  bootstrap_seed_with_view_id(input, None)
}

fn bootstrap_seed_with_view_id(
  input: BootstrapSeedInput,
  summary_view_id: Option(fluid_ids.StableId),
) -> Result(BootstrapSeed, CoreError) {
  use _ <- result.try(seed_requirement(
    input.minimum_sequence_number >= 0
      && input.sequence_number >= input.minimum_sequence_number,
    "invalid sequence numbers",
  ))
  use _ <- result.try(seed_requirement(
    input.profile != NativeMapSeed
      || input.bootstrap_map == fluid_container.Route("watershed", "root"),
    "native seed requires the native root route",
  ))
  use datastores <- result.try(
    list.try_fold(input.datastores, dict.new(), fn(stores, store) {
      use _ <- result.try(seed_requirement(
        result.is_ok(
          fluid_container.route_key(fluid_container.Route(store.id, "root")),
        )
          && store.package_path != []
          && list.all(store.package_path, fn(part) { part != "" }),
        "missing datastore metadata",
      ))
      use _ <- result.try(seed_requirement(
        !dict.has_key(stores, store.id),
        "duplicate datastore identity",
      ))
      Ok(dict.insert(stores, store.id, store))
    }),
  )
  use _ <- result.try(
    list.try_fold(input.aliases, dict.new(), fn(aliases, entry) {
      use _ <- result.try(seed_requirement(
        result.is_ok(
          fluid_container.route_key(fluid_container.Route(entry.0, "root")),
        )
          && dict.has_key(datastores, entry.1),
        "invalid datastore alias",
      ))
      use _ <- result.try(seed_requirement(
        !dict.has_key(datastores, entry.0) || entry.0 == entry.1,
        "alias conflicts with a datastore identity",
      ))
      use _ <- result.try(seed_requirement(
        !dict.has_key(aliases, entry.0),
        "duplicate datastore alias",
      ))
      Ok(dict.insert(aliases, entry.0, entry.1))
    }),
  )
  use channels <- result.try(case input.profile, input.channels {
    NativeMapSeed, [] -> {
      use _ <- result.try(seed_requirement(
        input.sequence_number == 0
          && input.bootstrap_map == fluid_container.Route("watershed", "root")
          && dict.has_key(datastores, "watershed"),
        "invalid native map initialization",
      ))
      Ok([
        ChannelSeed(
          input.bootstrap_map,
          channel.fluid_attributes(channel.MapChannel),
          channel.MapSnapshot([]),
        ),
      ])
    }
    _, channels -> Ok(channels)
  })
  use registered <- result.try(
    list.try_fold(channels, dict.new(), fn(registered, entry) {
      use key <- result.try(
        fluid_container.route_key(entry.route)
        |> result.map_error(fn(error) {
          BadBootstrapSeed(string.inspect(error))
        }),
      )
      use _ <- result.try(seed_requirement(
        dict.has_key(datastores, entry.route.data_store_id),
        "channel datastore is not registered",
      ))
      use _ <- result.try(seed_requirement(
        !dict.has_key(registered, key),
        "duplicate channel route",
      ))
      use attributes_type <- result.try(
        json.parse(
          json.to_string(entry.attributes),
          decode.at(["type"], decode.string),
        )
        |> result.map_error(fn(_) {
          BadBootstrapSeed("missing channel attributes")
        }),
      )
      use _ <- result.try(seed_requirement(
        attributes_type
          == channel.fluid_type_to_string(channel.snapshot_type(entry.snapshot)),
        "channel attributes do not match the snapshot",
      ))
      use snapshot_version <- result.try(
        json.parse(
          json.to_string(entry.attributes),
          decode.at(["snapshotFormatVersion"], decode.string),
        )
        |> result.map_error(fn(_) {
          BadBootstrapSeed("missing channel snapshot version")
        }),
      )
      use package_version <- result.try(
        json.parse(
          json.to_string(entry.attributes),
          decode.at(["packageVersion"], decode.string),
        )
        |> result.map_error(fn(_) {
          BadBootstrapSeed("missing channel package version")
        }),
      )
      use _ <- result.try(seed_requirement(
        snapshot_version != "" && package_version != "",
        "empty channel version",
      ))
      use _ <- result.try(seed_requirement(
        case channel.snapshot_type(entry.snapshot) {
          channel.MapChannel ->
            snapshot_version == "0.2" && package_version == "3.1.0"
          channel.TreeChannel ->
            snapshot_version == "0.0.0" && package_version == "3.1.0"
          _ ->
            snapshot_version == channel.snapshot_format_version(entry.snapshot)
            && package_version == "1"
        },
        "unsupported channel attributes",
      ))
      use _ <- result.try(case entry.snapshot {
        channel.TreeSnapshot(snapshot) -> {
          use _ <- result.try(seed_requirement(
            input.profile == RoutedSeed,
            "native seed cannot contain a tree",
          ))
          use compressor <- result.try(case input.compressor {
            Some(compressor) -> Ok(compressor)
            None ->
              Error(BadBootstrapSeed("tree seed requires a document compressor"))
          })
          use view_id <- result.try(matching_tree_view_id(
            input.tree_views,
            entry.route,
            summary_view_id,
          ))
          let #(_, _, snapshot_history) = tree_kernel.snapshot_parts(snapshot)
          use _ <- result.try(seed_requirement(
            snapshot_history.sequence_number == input.sequence_number
              && snapshot_history.minimum_sequence_number
              == input.minimum_sequence_number,
            "tree history does not match the document sequence point",
          ))
          tree_runtime.restore_unviewed(snapshot, view_id, compressor)
          |> result.map_error(fn(error) {
            BadSummaryChannel(key, string.inspect(error))
          })
          |> result.map(fn(_) { Nil })
        }
        snapshot ->
          channel.from_snapshot(snapshot, replica: "bootstrap-seed")
          |> result.map_error(fn(detail) { BadSummaryChannel(key, detail) })
          |> result.map(fn(_) { Nil })
      })
      Ok(dict.insert(registered, key, entry))
    }),
  )
  use _ <- result.try(
    list.try_each(input.tree_views, fn(view) {
      use key <- result.try(
        fluid_container.route_key(view.route)
        |> result.map_error(fn(error) {
          BadBootstrapSeed(string.inspect(error))
        }),
      )
      use entry <- result.try(
        dict.get(registered, key)
        |> result.replace_error(BadBootstrapSeed("unmatched tree view")),
      )
      seed_requirement(
        channel.snapshot_type(entry.snapshot) == channel.TreeChannel,
        "tree view names a non-tree channel",
      )
    }),
  )
  use root <- result.try(
    fluid_container.route_key(input.bootstrap_map)
    |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) }),
  )
  use root <- result.try(
    dict.get(registered, root)
    |> result.replace_error(BadBootstrapSeed("bootstrap map is not registered")),
  )
  use _ <- result.try(seed_requirement(
    channel.snapshot_type(root.snapshot) == channel.MapChannel,
    "bootstrap route is not a map",
  ))
  Ok(BootstrapSeed(
    BootstrapSeedInput(..input, channels: channels),
    summary_view_id,
  ))
}

fn matching_tree_view_id(
  views: List(TreeViewSeed),
  route: fluid_container.Route,
  fallback: Option(fluid_ids.StableId),
) -> Result(fluid_ids.StableId, CoreError) {
  case list.filter(views, fn(view) { view.route == route }), fallback {
    [view], _ -> Ok(view.view_id)
    [], Some(view_id) -> Ok(view_id)
    [], None -> Error(BadBootstrapSeed("tree channel has no matching view"))
    [_, _, ..], _ -> Error(BadBootstrapSeed("tree channel has duplicate views"))
  }
}

fn seed_requirement(valid: Bool, detail: String) -> Result(Nil, CoreError) {
  case valid {
    True -> Ok(Nil)
    False -> Error(BadBootstrapSeed(detail))
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Bootstrap
// ─────────────────────────────────────────────────────────────────────────────

/// The bootstrap seed that a fetched summary blob describes.
///
/// The load point comes from the blob, and from the blob *only*. This function
/// thus takes no `SummaryContext` value. The context of the server reports the
/// sequence number of the summarize operation, which the server assigned when
/// it sequenced that operation, after the writer captured and uploaded the
/// blob. Every operation that a peer got sequenced in that interval falls
/// between the two numbers. To seed from the context thus claims that the
/// seeded state is newer than it is, and no client replays the operations
/// between the two numbers. The served history starts after the number of the
/// context, it appears contiguous, and nothing reports a gap.
///
/// To seed from the number of the blob cannot lose those operations. When the
/// two numbers agree, the result is the same. When they differ, the interval
/// appears as a missing prefix, and `resume_bootstrap` reads it from storage.
/// The context still locates the blob, because `handle` is the tree SHA. It
/// does not describe the contents of that blob.
pub fn summary_from_blob(blob: SummaryBlob) -> Summary {
  Summary(
    sequence_number: blob.sequence_number,
    channels: list.map(blob.channels, fn(ch) { #(ch.address, ch.snapshot) }),
    members: blob.members,
  )
}

pub fn bootstrap(
  connected: ConnectedMessage(dynamic.Dynamic),
  summary summary: Option(Summary),
) -> Result(Bootstrapped, CoreError) {
  bootstrap_enveloped(lift_connection(connected), summary)
}

pub fn bootstrap_enveloped(
  connected: wire.ConnectionEnvelope,
  summary summary: Option(Summary),
) -> Result(Bootstrapped, CoreError) {
  let Summary(
    sequence_number: last_seen,
    channels: seeded,
    members: seed_members,
  ) =
    option.unwrap(
      summary,
      Summary(sequence_number: 0, channels: [], members: []),
    )
  use _ <- result.try(case summary {
    Some(_) ->
      seed_requirement(
        list.any(seeded, fn(entry) { entry.0 == root_address }),
        "native summary has no root map",
      )
    None -> Ok(Nil)
  })
  use minimum_sequence_number <- result.try(native_summary_floor(
    seeded,
    last_seen,
  ))
  use channels <- result.try(
    list.try_map(seeded, fn(entry) {
      use route <- result.try(
        fluid_container.route_from_path("/" <> entry.0)
        |> result.map_error(ContainerOperationFailed),
      )
      Ok(ChannelSeed(route, channel.snapshot_attributes(entry.1), entry.1))
    }),
  )
  use seed <- result.try(
    bootstrap_seed(
      BootstrapSeedInput(
        profile: NativeMapSeed,
        sequence_number: last_seen,
        minimum_sequence_number: minimum_sequence_number,
        members: seed_members,
        datastores: [DatastoreSeed("watershed", ["org.watershed"])],
        aliases: [#("root", "watershed")],
        channels: channels,
        bootstrap_map: fluid_container.Route("watershed", "root"),
        compressor: None,
        tree_views: [],
      ),
    ),
  )
  bootstrap_seeded_enveloped(connected, seed)
}

fn native_summary_floor(
  channels: List(#(String, channel.Snapshot)),
  head: Int,
) -> Result(Int, CoreError) {
  use floor <- result.try(
    list.try_fold(channels, None, fn(floor, entry) {
      let bounds = case entry.1 {
        channel.JsonOtWindowSnapshot(window) ->
          Some(#(window.head_sequence_number, window.window_floor))
        channel.RichTextOtWindowSnapshot(window) ->
          Some(#(window.head_sequence_number, window.window_floor))
        _ -> None
      }
      case bounds {
        None -> Ok(floor)
        Some(#(window_head, window_floor)) -> {
          use _ <- result.try(case window_head == head {
            True -> Ok(Nil)
            False ->
              Error(
                ChannelBoundaryFailed(channel.UnsupportedOtWindow(
                  "native OT window head does not match the summary",
                )),
              )
          })
          case floor {
            None -> Ok(Some(window_floor))
            Some(previous) if previous == window_floor -> Ok(floor)
            Some(_) ->
              Error(
                ChannelBoundaryFailed(channel.UnsupportedOtWindow(
                  "native OT windows have inconsistent floors",
                )),
              )
          }
        }
      }
    }),
  )
  Ok(option.unwrap(floor, 0))
}

pub fn bootstrap_seeded(
  connected: ConnectedMessage(dynamic.Dynamic),
  seed: BootstrapSeed,
) -> Result(Bootstrapped, CoreError) {
  bootstrap_seeded_enveloped(lift_connection(connected), seed)
}

pub fn bootstrap_seeded_enveloped(
  connected: wire.ConnectionEnvelope,
  seed: BootstrapSeed,
) -> Result(Bootstrapped, CoreError) {
  bootstrap_seeded_with_persistence(connected, seed, None)
}

fn bootstrap_seeded_with_persistence(
  connection: wire.ConnectionEnvelope,
  seed: BootstrapSeed,
  persistence: Option(fluid_document.DocumentSummary),
) -> Result(Bootstrapped, CoreError) {
  let connected = connection.handshake
  let BootstrapSeed(input, summary_view_id) = seed
  use entries <- result.try(
    list.try_map(input.channels, fn(entry) {
      use key <- result.try(
        fluid_container.route_key(entry.route)
        |> result.map_error(fn(error) {
          BadBootstrapSeed(string.inspect(error))
        }),
      )
      Ok(#(key, entry))
    }),
  )
  use #(channels, channel_order) <- result.try(load_channels(
    entries,
    connected.client_id,
    input.compressor,
    input.tree_views,
    summary_view_id,
    input.sequence_number,
    input.minimum_sequence_number,
  ))
  start_core(
    connection,
    input.sequence_number,
    input.members,
    channels,
    channel_order,
    Routing(
      input.profile,
      dict.from_list(
        list.map(input.datastores, fn(store) { #(store.id, store.package_path) }),
      ),
      dict.from_list(input.aliases),
      dict.from_list(
        list.map(entries, fn(entry) { #(entry.0, entry.1.attributes) }),
      ),
      input.bootstrap_map,
    ),
    input.compressor,
    input.minimum_sequence_number,
    persistence,
  )
}

pub fn bootstrap_document(
  connected: ConnectedMessage(dynamic.Dynamic),
  summary: fluid_document.DocumentSummary,
) -> Result(Bootstrapped, CoreError) {
  bootstrap_document_enveloped(lift_connection(connected), summary)
}

pub fn bootstrap_document_enveloped(
  connected: wire.ConnectionEnvelope,
  summary: fluid_document.DocumentSummary,
) -> Result(Bootstrapped, CoreError) {
  use seed <- result.try(document_seed(summary))
  bootstrap_seeded_with_persistence(connected, seed, Some(summary))
}

fn lift_connection(
  connected: ConnectedMessage(dynamic.Dynamic),
) -> wire.ConnectionEnvelope {
  wire.ConnectionEnvelope(
    handshake: ConnectedMessage(..connected, initial_messages: []),
    initial_messages: list.map(connected.initial_messages, fn(message) {
      wire.SequencedEnvelope(message, None)
    }),
  )
}

/// Build the checked seed used by document-summary bootstrap.
pub fn document_seed(
  summary: fluid_document.DocumentSummary,
) -> Result(BootstrapSeed, CoreError) {
  use datastores <- result.try(
    list.try_map(fluid_document.datastores(summary), fn(store) {
      Ok(DatastoreSeed(store.id, store.package_path))
    }),
  )
  let channels =
    list.flat_map(fluid_document.datastores(summary), fn(store) {
      list.map(store.channels, fn(item) {
        ChannelSeed(
          fluid_container.Route(store.id, item.id),
          item.attributes,
          item.snapshot,
        )
      })
    })
  use root_store <- result.try(
    list.key_find(fluid_document.aliases(summary), "root")
    |> result.replace_error(BadBootstrapSeed("root alias is missing")),
  )
  use root <- result.try(
    list.find(channels, fn(entry) {
      let ChannelSeed(fluid_container.Route(store, _), _, snapshot) = entry
      store == root_store
      && case snapshot {
        channel.MapSnapshot(_) -> True
        _ -> False
      }
    })
    |> result.replace_error(BadBootstrapSeed("bootstrap map is missing")),
  )
  let ChannelSeed(root_route, _, _) = root
  bootstrap_seed_with_view_id(
    BootstrapSeedInput(
      profile: RoutedSeed,
      sequence_number: fluid_document.sequence_number(summary),
      minimum_sequence_number: fluid_document.minimum_sequence_number(summary),
      members: fluid_document.members(summary),
      datastores: datastores,
      aliases: fluid_document.aliases(summary),
      channels: channels,
      bootstrap_map: root_route,
      compressor: fluid_document.compressor(summary),
      tree_views: [],
    ),
    Some(fluid_document.view_id(summary)),
  )
}

fn start_core(
  connection: wire.ConnectionEnvelope,
  last_seen: Int,
  seed_members: List(Int),
  channels: Dict(String, ChannelState),
  channel_order: List(String),
  routing: Routing,
  compressor: Option(fluid_ids.Compressor),
  minimum_sequence_number: Int,
  persistence: Option(fluid_document.DocumentSummary),
) -> Result(Bootstrapped, CoreError) {
  let connected = connection.handshake
  let core =
    Core(
      client_id: connected.client_id,
      routing: routing,
      compressor: compressor,
      tree_checkouts: initial_tree_checkouts(connected.client_id, channels),
      live_anchors: live_anchor.new(),
      live_views: dict.new(),
      live_namespace: None,
      tree_publication_scopes: dict.new(),
      active_tree_transaction: None,
      active_tree_transaction_checkouts: None,
      persistence: persistence,
      minimum_sequence_number: minimum_sequence_number,
      channels: channels,
      channel_order: channel_order,
      detached: dict.new(),
      local_datastores: dict.new(),
      bindings: dict.new(),
      alias_claims: dict.new(),
      prepared_attachments: [],
      next_client_sequence_number: 1,
      last_seen_sequence_number: last_seen,
      last_summary_sequence_number: case connected.summary_context {
        Some(context) -> context.sequence_number
        None -> last_seen
      },
      summary_head: case connected.summary_context {
        Some(context) -> Some(context.handle)
        None -> None
      },
      inbound: case persistence {
        Some(summary) -> fluid_document.inbound_state(summary)
        None -> fluid_inbound.new(fluid_inbound.default_limits())
      },
      in_flight: [],
      out_of_order: [],
      reconnect_barrier: None,
      recovery_replay: None,
      // Seeded from the checkpoint, **not** from the handshake's roster, and
      // advanced by the `join`/`leave` messages in the replay itself. Seeding
      // from `initialClients` — the room as it is *now* — time-shifts every
      // historical operation's membership forward, so a client replaying a
      // settled consensus proposal recomputes its quorum against a room that
      // did not exist when the proposal was made, and writes itself into it.
      members: set.from_list(seed_members),
      live_members: roster_of(connected),
      // Suppresses the live-path defences in `quorum_of` while history is
      // being reconstructed. See `ingest` on `Core`.
      ingest: Replaying,
      owed: dict.new(),
    )

  use core <- result.try(case persistence {
    None -> advance_tree_positions(core, last_seen)
    Some(_) -> Ok(core)
  })
  use core <- result.try(case persistence {
    None -> sync_tree_checkouts(core)
    Some(_) -> Ok(core)
  })
  use core <- result.try(replay_envelopes(core, connection.initial_messages))
  let checkpoint =
    option.unwrap(
      connected.checkpoint_sequence_number,
      core.last_seen_sequence_number,
    )
  case persistence, settle_bootstrap(core, checkpoint) {
    _, MissingPrefix(core, checkpoint, from, to) ->
      Ok(MissingPrefix(core, checkpoint, from, to))
    None, Complete(core) -> {
      use core <- result.try(advance_tree_positions(
        core,
        core.last_seen_sequence_number,
      ))
      use core <- result.try(sync_tree_checkouts(core))
      Ok(Complete(core))
    }
    Some(_), complete -> Ok(complete)
  }
}

fn initial_tree_checkouts(
  runtime_id: String,
  channels: Dict(String, ChannelState),
) -> Dict(String, tree_branch.Forest) {
  dict.fold(channels, dict.new(), fn(checkouts, address, state) {
    case state {
      channel.TreeState(tree) ->
        dict.insert(
          checkouts,
          address,
          tree_branch.new(
            tree_branch.origin(runtime_id, "document", address),
            tree,
          ),
        )
      _ -> checkouts
    }
  })
}

pub fn root_channel_address(core: Core) -> Result(String, CoreError) {
  use key <- result.try(
    fluid_container.route_key(core.routing.bootstrap_map)
    |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) }),
  )
  use _ <- result.try(require_channel_type(core, key, channel.MapChannel))
  Ok(key)
}

pub fn resolve_handle_address(
  core: Core,
  value: Json,
) -> Result(String, CoreError) {
  resolve_routed_handle(core, handle.absolute_routed_address(value))
}

/// Resolve one route and check its stored channel type.
pub fn resolve_typed_handle(
  core: Core,
  value: Json,
  expected: channel.ChannelType,
) -> Result(String, CoreError) {
  use address <- result.try(resolve_handle_address(core, value))
  use _ <- result.try(require_channel_type(core, address, expected))
  Ok(address)
}

@internal
pub fn typed_resolution_error(error: CoreError) -> String {
  case error {
    WrongChannelType(_, channel.MvRegisterChannel, _) ->
      "address does not name an MV-register channel"
    _ -> string.inspect(error)
  }
}

@internal
pub fn owns_live_tree(
  core: Core,
  address: String,
  token: tree_live.ViewToken,
) -> Bool {
  case dict.get(core.tree_checkouts, address) {
    Error(Nil) -> False
    Ok(forest) ->
      tree_live.view_matches(
        token,
        live_origin(core, address, forest),
        tree_live.checkout(token),
      )
  }
}

/// Resolve an attached tree only when its stored schema admits this view.
pub fn resolve_tree(
  core: Core,
  value: Json,
  view: tree_schema.ViewSchema,
) -> Result(String, CoreError) {
  use address <- result.try(resolve_handle_address(core, value))
  use state <- result.try(tree_channel(core, address))
  use _ <- result.try(
    tree_schema.can_view(tree_kernel.stored_schema(state), view)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  Ok(address)
}

/// Open an attached tree without requiring the view to read its current schema.
pub fn open_tree(core: Core, value: Json) -> Result(String, CoreError) {
  use address <- result.try(resolve_handle_address(core, value))
  use _ <- result.try(tree_channel(core, address))
  Ok(address)
}

@internal
pub fn open_live_tree(
  core: Core,
  marker: Option(Json),
  view: tree_schema.ViewSchema,
  inspect: Bool,
) -> Result(#(Core, String, tree_live.ViewToken), tree_error.Error) {
  use address <- result.try(live_tree_address(core, marker))
  let request = case inspect {
    True -> tree_live.Inspect(view)
    False -> tree_live.Bind(view)
  }
  use #(core, response, _, _) <- result.try(live_request(
    core,
    address,
    tree_types.DocumentCheckout,
    view,
    request,
  ))
  case response {
    tree_live.Bound(token) -> Ok(#(core, address, token))
    _ -> Error(tree_error.RuntimeFailure("Unexpected tree binding response"))
  }
}

@internal
pub fn live_tree_address(
  core: Core,
  marker: Option(Json),
) -> Result(String, tree_error.Error) {
  let route = case marker {
    Some(value) ->
      handle.absolute_routed_address(value)
      |> result.map_error(fn(error) {
        tree_error.InvalidHandle(string.inspect(error))
      })
    None -> {
      use root <- result.try(
        root_channel_address(core) |> result.map_error(live_core_error),
      )
      use value <- result.try(
        get(core, root, "tree")
        |> result.map_error(fn(_) { tree_error.MissingBinding("tree") }),
      )
      use context <- result.try(
        handle_context(root) |> result.map_error(live_core_error),
      )
      handle.routed_address(value, context)
      |> result.map_error(fn(error) {
        tree_error.InvalidHandle(string.inspect(error))
      })
    }
  }
  use route <- result.try(route)
  use address <- result.try(
    resolve_routed_handle(core, Ok(route))
    |> result.map_error(live_core_error),
  )
  use _ <- result.try(
    tree_channel(core, address) |> result.map_error(live_core_error),
  )
  Ok(address)
}

/// Bind a handle to the datastore of its source channel.
pub fn bind_handle(
  core: Core,
  source: Json,
  value: Json,
) -> Result(Json, CoreError) {
  use source <- result.try(resolve_handle_address(core, source))
  use context <- result.try(handle_context(source))
  use address <- result.try(resolve_routed_handle(
    core,
    handle.routed_address(value, context),
  ))
  Ok(handle.encode_handle(address))
}

fn resolve_routed_handle(
  core: Core,
  address: Result(String, handle.HandleError),
) -> Result(String, CoreError) {
  use address <- result.try(
    address
    |> result.map_error(fn(error) {
      ContainerOperationFailed(fluid_container.InvalidRoute(
        "handle",
        string.inspect(error),
      ))
    }),
  )
  use address <- result.try(resolve_alias(core, address))
  case has_channel(core, address) {
    True -> Ok(address)
    False -> Error(UnknownChannel(address, core.last_seen_sequence_number))
  }
}

fn resolve_alias(core: Core, address: String) -> Result(String, CoreError) {
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  let datastore =
    dict.get(core.routing.aliases, route.data_store_id)
    |> result.unwrap(route.data_store_id)
  fluid_container.route_key(fluid_container.Route(datastore, route.channel_id))
  |> result.map_error(ContainerOperationFailed)
}

pub fn new_channel_address(
  core: Core,
  id: String,
) -> Result(String, CoreError) {
  fluid_container.route_key(fluid_container.Route(
    core.routing.bootstrap_map.data_store_id,
    id,
  ))
  |> result.map_error(ContainerOperationFailed)
}

pub fn new_channel_address_in(
  core: Core,
  store_id: String,
  channel_id: String,
) -> Result(String, CoreError) {
  use _ <- result.try(seed_requirement(
    {
      dict.has_key(core.routing.datastores, store_id)
      || dict.has_key(core.local_datastores, store_id)
    }
      && !dict.has_key(core.routing.aliases, store_id),
    "channel datastore is not declared",
  ))
  use address <- result.try(
    fluid_container.route_key(fluid_container.Route(store_id, channel_id))
    |> result.map_error(ContainerOperationFailed),
  )
  use _ <- result.try(seed_requirement(
    !has_channel(core, address)
      && !dict.has_key(core.routing.channel_attributes, address),
    "duplicate channel route",
  ))
  Ok(address)
}

pub fn resume_bootstrap(
  core: Core,
  checkpoint checkpoint: Int,
  deltas deltas: List(SequencedDocumentMessage(dynamic.Dynamic)),
) -> Result(Bootstrapped, CoreError) {
  resume_bootstrap_envelopes(
    core,
    checkpoint,
    list.map(deltas, fn(message) { wire.SequencedEnvelope(message, None) }),
  )
}

pub fn resume_bootstrap_envelopes(
  core: Core,
  checkpoint checkpoint: Int,
  deltas deltas: List(wire.SequencedEnvelope),
) -> Result(Bootstrapped, CoreError) {
  let before = core.last_seen_sequence_number
  use core <- result.try(replay_envelopes(core, deltas))
  case core.out_of_order != [] && core.last_seen_sequence_number == before {
    True ->
      Error(HistoryGap(
        "history catch-up made no progress past sequence number "
        <> int.to_string(before)
        <> " (server storage is missing the range)",
      ))
    False -> Ok(settle_bootstrap(core, checkpoint))
  }
}

fn replay_envelopes(
  core: Core,
  messages: List(wire.SequencedEnvelope),
) -> Result(Core, CoreError) {
  use core <- result.map(
    list.try_fold(messages, Core(..core, ingest: Replaying), fn(core, envelope) {
      handle_envelope(core, envelope)
      |> result.map(fn(outcome) { outcome.0 })
    }),
  )
  Core(..core, ingest: Live)
}

/// The hand-off from the replay to the live traffic.
///
/// `Complete` is the only outcome that ends a bootstrap. `MissingPrefix` asks
/// for another page, and it returns through `resume_bootstrap`. This function
/// is thus the one place that can take the roster of the handshake, exactly one
/// time, whatever number of pages the history needed.
///
/// The reconstruction before this point is exact in both routes. From sequence
/// number zero, the `join` and `leave` messages build the roster from nothing.
/// From a checkpoint, they advance the roster that the blob recorded. This
/// function is thus not a correction. It is the hand-off itself. A replay
/// reasons about the room at each historical sequence point, and after this
/// point only the current sequence point matters.
fn settle_bootstrap(core: Core, checkpoint: Int) -> Bootstrapped {
  case core.out_of_order {
    []
      if core.routing.profile == RoutedSeed
      && core.last_seen_sequence_number < checkpoint
    ->
      MissingPrefix(
        core: core,
        checkpoint: checkpoint,
        from: core.last_seen_sequence_number,
        to: checkpoint,
      )
    [] ->
      Complete(
        Core(
          ..core,
          last_seen_sequence_number: int.max(
            core.last_seen_sequence_number,
            checkpoint,
          ),
          members: core.live_members,
        ),
      )
    [head, ..] ->
      MissingPrefix(
        core: core,
        checkpoint: checkpoint,
        from: core.last_seen_sequence_number,
        to: head.message.sequence_number - 1,
      )
  }
}

/// The roster to record in a summary, as kernel-side integer ids.
///
/// `summarize` runs on a synchronized client only. At that moment
/// `core.members` *is* the roster at `core.last_seen_sequence_number`, which is
/// the sequence number that the blob records. That pair makes the checkpoint
/// roster meaningful, and it is the reason that the client captures the two
/// values together.
pub fn summary_members(core: Core) -> List(Int) {
  core.members |> set.to_list |> list.sort(by: int.compare)
}

pub fn summary_channels(
  core: Core,
) -> Result(List(#(String, Snapshot)), CoreError) {
  use _ <- result.try(require_no_tree_transaction(core, "summary"))
  list.try_map(core.channel_order, fn(address) {
    use state <- result.try(
      dict.get(core.channels, address)
      |> result.replace_error(BadSummaryChannel(
        address,
        "registered channel has no state",
      )),
    )
    use snapshot <- result.try(
      channel.snapshot_at(
        state,
        core.last_seen_sequence_number,
        core.minimum_sequence_number,
      )
      |> result.map_error(ChannelBoundaryFailed),
    )
    Ok(#(address, snapshot))
  })
}

pub fn capture_summary(
  core: Core,
) -> Result(fluid_document.DocumentSummary, CoreError) {
  capture_summary_state(core, True)
}

pub fn generate_summary(
  core: Core,
) -> Result(#(Core, fluid_document.DocumentSummary), CoreError) {
  use captured <- result.try(capture_summary_state(core, True))
  use generated <- result.try(case core.persistence {
    Some(_) ->
      fluid_document.generated(captured)
      |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) })
    None -> Ok(captured)
  })
  Ok(#(Core(..core, persistence: Some(generated)), generated))
}

fn capture_summary_state(
  core: Core,
  require_synced: Bool,
) -> Result(fluid_document.DocumentSummary, CoreError) {
  use _ <- result.try(require_no_tree_transaction(core, "summary"))
  use _ <- result.try(
    seed_requirement(
      core.ingest == Live
        && { !require_synced || core.in_flight == [] }
        && core.out_of_order == []
        && dict.size(core.detached) == 0,
      case require_synced {
        True -> "summary requires a synchronized document"
        False -> "summary evidence requires a live document"
      },
    ),
  )
  use channels <- result.try(summary_channels(core))
  case core.persistence {
    Some(previous) ->
      fluid_document.capture(
        previous,
        channels,
        core.compressor,
        fluid_document.CaptureRouting(
          dict.to_list(core.routing.aliases),
          dict.to_list(core.routing.datastores),
          dict.to_list(core.routing.channel_attributes),
        ),
      )
      |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) })
    None ->
      fluid_document.native(
        core.last_seen_sequence_number,
        core.minimum_sequence_number,
        set.to_list(core.members),
        channels,
      )
      |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) })
  }
}

@internal
pub fn pending_summary_evidence(core: Core) -> Result(Json, CoreError) {
  use captured <- result.try(capture_summary_state(core, False))
  use encoded <- result.try(
    fluid_document.encode(captured)
    |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) }),
  )
  Ok(
    json.object([
      #("sequenceNumber", json.int(fluid_document.sequence_number(captured))),
      #("tree", summary_entry_evidence(encoded)),
    ]),
  )
}

fn summary_entry_evidence(entry: fluid_summary.SummaryEntry) -> Json {
  case entry {
    fluid_summary.SummaryTree(entries) ->
      json.object([
        #("type", json.string("tree")),
        #(
          "entries",
          json.array(entries, fn(entry) {
            json.array(
              [json.string(entry.0), summary_entry_evidence(entry.1)],
              fn(value) { value },
            )
          }),
        ),
      ])
    fluid_summary.SummaryBlob(bytes) ->
      json.object([
        #("type", json.string("blob")),
        #("base64", json.string(bit_array.base64_encode(bytes, True))),
      ])
    fluid_summary.SummaryHandle(path, kind) ->
      json.object([
        #("type", json.string("handle")),
        #("kind", json.string(string.inspect(kind))),
        #("path", json.string(path)),
      ])
  }
}

pub fn is_synced(core: Core) -> Bool {
  core.in_flight == [] && core.active_tree_transaction == None
}

/// How far the document moved past the newest checkpoint that this client knows
/// about. The automatic policy compares this number with its threshold, and a
/// diagnostic view can show it. On a document that no client has summarized,
/// this number is the full length of the log, which is the cost that every
/// client that joins pays.
///
/// The count is in **sequenced messages**, and not in edits. A server sequences
/// a batch of submitted operations as one message, so a burst of writes moves
/// this number much less than the number of writes. Messages are the correct
/// unit, because a client that joins replays messages.
pub fn operations_since_summary(core: Core) -> Int {
  int.max(0, core.last_seen_sequence_number - core.last_summary_sequence_number)
}

/// Whether this client must summarize now, under `policy`.
///
/// This test is stricter than `is_synced`, and that is deliberate. `is_synced`
/// reports only that there is no local edit without an ack. A summary is a
/// claim about the confirmed state at one sequence point, so every condition
/// that puts the core away from that point refuses the summary:
///
///   - `Replaying`: the core is at a historical position, and the roster that
///     it would record is the room at the checkpoint, and not the room now.
///   - `in_flight`: there is a local edit that the blob would omit, and it
///     would report nothing. `summarize` refuses in this state, so the policy
///     must not ask.
///   - `out_of_order`: a `requestOps` round is open, so the confirmed state is
///     a prefix of the state that the server already sequenced.
pub fn wants_summary(core: Core, policy: Policy) -> Bool {
  core.ingest == Live
  && core.in_flight == []
  && core.active_tree_transaction == None
  && core.out_of_order == []
  && operations_since_summary(core) >= summary_policy.policy_threshold(policy)
}

/// How long this client waits before it acts on `wants_summary`.
///
/// The delay comes from the client id, and not from a random source. Every
/// client in the room crosses the threshold on the same operation. A derived
/// delay thus spreads the clients deterministically. A test can reproduce it,
/// and neither target needs a random number generator. The first summary that
/// sequences advances the `last_summary_sequence_number` value of every other
/// client, so the rest of the room checks again and stops.
///
/// The multiplication does necessary work. A server gives out the client ids in
/// sequence, so `id % window` puts a whole room within a few milliseconds of
/// each other. That result is deterministic, and it spreads nothing. To scramble
/// the id first turns two adjacent ids into two distant delays, which is the
/// purpose of the window. The `% 100_003` operation keeps the product inside the
/// range of integers that JavaScript represents exactly.
pub fn summary_jitter_milliseconds(core: Core, policy: Policy) -> Int {
  case summary_policy.policy_jitter_milliseconds(policy) {
    window if window <= 0 -> 0
    window -> {
      let id = int.absolute_value(client_id_to_int(core.client_id)) % 100_003
      id * 2_654_435_761 % window
    }
  }
}

pub fn build_summarize(
  core: Core,
  handle handle: String,
  message message: String,
  reference_sequence_number reference_sequence_number: Int,
) -> #(Core, wire.OutboundOperation) {
  let client_sequence_number = core.next_client_sequence_number
  let head = case core.summary_head {
    Some(head) -> head
    None -> ""
  }
  let outbound =
    wire_op.outbound_summarize_operation(
      client_sequence_number: client_sequence_number,
      reference_sequence_number: reference_sequence_number,
      handle: handle,
      message: message,
      parents: case core.summary_head {
        Some(head) -> [head]
        None -> []
      },
      head: head,
    )
  #(
    Core(..core, next_client_sequence_number: client_sequence_number + 1),
    outbound,
  )
}

fn load_channels(
  seeded: List(#(String, ChannelSeed)),
  replica: String,
  compressor: Option(fluid_ids.Compressor),
  views: List(TreeViewSeed),
  summary_view_id: Option(fluid_ids.StableId),
  head: Int,
  floor: Int,
) -> Result(#(Dict(String, ChannelState), List(String)), CoreError) {
  list.try_fold(seeded, #(dict.new(), []), fn(acc, entry) {
    let #(channels, channel_order) = acc
    let #(address, seed) = entry
    use state <- result.try(case seed.snapshot {
      channel.TreeSnapshot(snapshot) -> {
        use compressor <- result.try(case compressor {
          Some(compressor) -> Ok(compressor)
          None ->
            Error(BadBootstrapSeed("tree seed requires a document compressor"))
        })
        use view_id <- result.try(matching_tree_view_id(
          views,
          seed.route,
          summary_view_id,
        ))
        tree_runtime.restore_unviewed(snapshot, view_id, compressor)
        |> result.map(channel.TreeState)
        |> result.map_error(fn(error) {
          BadSummaryChannel(address, string.inspect(error))
        })
      }
      channel.JsonOtSnapshot(_)
      | channel.JsonOtWindowSnapshot(_)
      | channel.RichTextOtSnapshot(_)
      | channel.RichTextOtWindowSnapshot(_) ->
        channel.from_snapshot_at(seed.snapshot, replica, head, floor)
        |> result.map_error(ChannelBoundaryFailed)
      snapshot ->
        channel.from_snapshot(snapshot, replica: replica)
        |> result.map_error(fn(detail) {
          BadSummaryChannel(address: address, detail: detail)
        })
    })
    Ok(#(
      dict.insert(channels, address, state),
      list.unique(list.append(channel_order, [address])),
    ))
  })
}

// ─────────────────────────────────────────────────────────────────────────────
// Reconnect
// ─────────────────────────────────────────────────────────────────────────────

/// Enter the reconnect state. Keep the roster that the core holds, and return
/// to the replaying state.
///
/// The function does **not** replace the roster with the roster of the new
/// handshake yet, and that is deliberate. `resume_bootstrap` replays the
/// operations that sequenced while the client was absent, and the core must
/// judge those operations against the room at *that* time. That room is the
/// last roster that the client knew, advanced by the `join` and `leave`
/// messages inside the gap that it replays. To take `initialClients` here would
/// apply the room after the reconnect to the operations from before the
/// reconnect. That is the same shift in time that breaks a cold join, over a
/// shorter interval. `settle_bootstrap` takes the new roster after the gap
/// closes.
pub fn adopt_reconnect(
  core: Core,
  connected: ConnectedMessage(dynamic.Dynamic),
) -> Result(Core, CoreError) {
  use _ <- result.try(require_no_tree_transaction(core, "reconnect"))
  use recovery_replay <- result.try(case core.recovery_replay {
    None -> Ok(None)
    Some(RecoveryReplay(sequenced, authoring_points)) -> {
      use sequenced <- result.try(adopt_reconnect(sequenced, connected))
      Ok(Some(RecoveryReplay(sequenced, authoring_points)))
    }
  })
  let needs_barrier =
    has_pending_tree(core)
    || has_pending_alias(core)
    || option.is_some(core.recovery_replay)
  // `members` is left exactly as it was: it is the roster at
  // `last_seen_sequence_number`, which is precisely where the replay about to
  // happen starts. The gap's own `join`/`leave` messages then advance it —
  // including the `leave` for the id we held before dropping and the `join` for
  // the one we were just assigned — so the roster arrives at the post-reconnect
  // room by walking the log rather than by being told the answer up front.
  //
  // The handshake's roster is not discarded, just deferred: `settle_bootstrap`
  // adopts `live_members` when the gap closes. That ordering is what keeps the
  // merge hazard away — nothing is unioned, so a client that left during the
  // gap cannot be resurrected, and its signoffs still drain at the sequence
  // point its `leave` actually occupies.
  Ok(
    Core(
      ..core,
      client_id: connected.client_id,
      next_client_sequence_number: case core.client_id == connected.client_id {
        True -> core.next_client_sequence_number
        False -> 1
      },
      reconnect_barrier: case core.reconnect_barrier, needs_barrier {
        Some(barrier), _ ->
          Some(ReconnectBarrier(
            list.unique([core.client_id, ..barrier.previous_clients]),
            False,
          ))
        None, True -> Some(ReconnectBarrier([core.client_id], False))
        None, False -> None
      },
      live_members: roster_of(connected),
      // The gap about to be replayed is history, not live traffic, so the
      // defences in `quorum_of` must be off for it. They exist for a hazard that
      // cannot occur here — a `join` lost or reordered against the operation
      // after it — and applying them is actively wrong on this path: unioning
      // *self* into the quorum of an operation sequenced before we reconnected
      // claims a signoff for an id that did not exist when that operation was
      // made, and no other replica agrees. `go_live` clears this when the gap
      // closes.
      ingest: Replaying,
      recovery_replay: recovery_replay,
    ),
  )
}

/// The sequence number that a reconnect must send `requestOps` from. The result
/// is `None` when the handshake left nothing to catch up on.
///
/// A reconnect must ask for its own gap. `adopt_reconnect` does not replay
/// `initial_messages`, and that is deliberate. Only an inbound sequenced
/// operation can thus move `last_seen_sequence_number` up to the checkpoint of
/// the handshake, and no server sends one without a request. floodgate ignores
/// `lastSeenSequenceNumber` completely, and it removes the joining client from
/// the broadcast of the *own* join operation of that client. A client that
/// rejoins a room where no other client writes thus receives nothing at all. To
/// wait for the next edit of a peer is not a catch-up plan. It is a chance, and
/// a quiet room never gives it.
///
/// The result is `last_seen_sequence_number`, and not
/// `last_seen_sequence_number + 1`. `requestOps` excludes `from` on both
/// servers, and this value agrees with what `handle_sequenced` already asks for
/// when a live operation shows a gap.
///
/// The checkpoint is almost always ahead on a write reconnect, because floodgate
/// sequences the `join` operation of the rejoining client and reports *that*
/// operation as the checkpoint. This function thus returns `Some` also for a
/// reconnect that missed no application traffic.
pub fn catch_up_from(core: Core, checkpoint: Int) -> Option(Int) {
  case checkpoint > core.last_seen_sequence_number {
    True -> Some(core.last_seen_sequence_number)
    False -> None
  }
}

/// A pending tree or alias can replay only after the old session closes.
pub fn reconnect_ready(core: Core, checkpoint: Int) -> Bool {
  core.last_seen_sequence_number >= checkpoint
  && case core.reconnect_barrier {
    None -> True
    Some(barrier) ->
      barrier.new_joined && list.is_empty(barrier.previous_clients)
  }
}

pub fn reconnect_barrier_active(core: Core) -> Bool {
  core.reconnect_barrier != None
}

/// The hand-off from the catch-up of a reconnect to the live traffic.
///
/// This function is the equivalent of `settle_bootstrap`, for the route that
/// never passes through it. It exists so that exactly one place on this path
/// puts `ingest` back at `Live`. The replay position thus cannot outlast the
/// gap and disable `quorum_of` for the rest of the session.
pub fn go_live(core: Core) -> Core {
  Core(..core, ingest: Live, reconnect_barrier: None, recovery_replay: None)
}

/// The quorum that the core judges a sequenced operation against: the roster at
/// the sequence point of that operation, and, for a live operation only, this
/// client and the author of the operation.
///
/// The function adds those two as a protection. It does not assume that they are
/// present. A quorum without a connected client accepts too early. That was the
/// fault that this code replaced, which used a fixed `[self, author]` list and
/// never read the room. But a quorum that names a client outside the room can
/// never become empty, and the pact then never completes. This client and the
/// author are the two clients that the core knows are live: one of them is this
/// client, and the other one just had an operation sequenced. To include them
/// thus cannot stop a pact, and it covers a join message that the client lost,
/// or that arrived after the operation that follows it.
///
/// **That reasoning holds on the live path only.** A replay reads a complete,
/// ordered log, in which no join can be absent. "This client is live" is then a
/// false premise. For an operation that sequenced before this client joined,
/// the client was not in the room, and to add it to the quorum puts it in a
/// quorum that it was never part of. A settled consensus proposal then rebuilds
/// as pending on this client, and it never completes. The protections are thus
/// for the live path only.
///
/// An author of `None` is a system message, and not the client `0`. The earlier
/// code converted it to `0` and added a member that never signs off.
fn quorum_of(core: Core, author: Option(String)) -> List(Int) {
  case core.ingest {
    Replaying -> core.members |> set.to_list
    Live -> quorum_with_live_defences(core, author)
  }
}

fn quorum_with_live_defences(core: Core, author: Option(String)) -> List(Int) {
  core.members
  |> set.insert(client_id_to_int(core.client_id))
  |> fn(members) {
    case author {
      None -> members
      Some(id) -> set.insert(members, client_id_to_int(id))
    }
  }
  |> set.to_list
}

/// The connected roster that a handshake carries, as kernel-side integer ids.
/// The function adds this client, because the server builds `initialClients`
/// from the presence map of the document, and that map does not have to contain
/// the client that the server answers.
fn roster_of(connected: ConnectedMessage(dynamic.Dynamic)) -> Set(Int) {
  connected.initial_clients
  |> list.map(fn(client) { client_id_to_int(client.client_id) })
  |> set.from_list
  |> set.insert(client_id_to_int(connected.client_id))
}

pub fn resubmit(
  core: Core,
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  use _ <- result.try(require_no_tree_transaction(core, "resubmit"))
  use prepared <- result.try(
    core.channels
    |> dict.to_list
    |> list.try_fold([], fn(commits, entry) {
      let address = entry.0
      case entry.1 {
        channel.TreeState(state) ->
          tree_kernel.resubmit_commits_with_schema(state)
          |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
          |> result.map(fn(pending) {
            list.append(
              commits,
              list.map(pending, fn(entry) { #(address, entry.0, entry.1) }),
            )
          })
        _ -> Ok(commits)
      }
    }),
  )
  use
    #(
      core,
      compressor,
      remaining,
      next_client_sequence_number,
      new_in_flight,
      outbound,
    )
  <- result.try(
    list.try_fold(
      list.index_map(core.in_flight, fn(entry, index) { #(entry, index) }),
      #(
        core,
        core.compressor,
        prepared,
        core.next_client_sequence_number,
        [],
        [],
      ),
      fn(acc, indexed_entry) {
        let #(entry, original_index) = indexed_entry
        let #(
          core,
          compressor,
          remaining,
          client_sequence_number,
          entries,
          outbounds,
        ) = acc
        case entry {
          InFlightBatch(pending: [], ..) -> {
            use #(compressor, remaining, updated, sent) <- result.try(
              resubmit_tree_batch(
                core,
                compressor,
                remaining,
                entry,
                client_sequence_number,
                !list.any(
                  list.drop(core.in_flight, original_index + 1),
                  in_flight_has_tree_items(core, _),
                ),
              ),
            )
            Ok(#(
              core,
              compressor,
              remaining,
              client_sequence_number + 1,
              list.append(entries, [updated]),
              list.append(outbounds, [sent]),
            ))
          }
          InFlightBatch(pending: [_, _, ..], ..)
          | InFlightBatch(pending: [InFlightBatch(..)], ..) ->
            case in_flight_has_tree_items(core, entry) {
              True -> {
                use #(compressor, remaining, updated, sent) <- result.try(
                  resubmit_coalesced_tree_batch(
                    core,
                    compressor,
                    remaining,
                    entry,
                    client_sequence_number,
                    !list.any(
                      list.drop(core.in_flight, original_index + 1),
                      in_flight_has_tree_items(core, _),
                    ),
                  ),
                )
                Ok(#(
                  core,
                  compressor,
                  remaining,
                  client_sequence_number + 1,
                  list.append(entries, [updated]),
                  list.append(outbounds, [sent]),
                ))
              }
              False -> {
                use #(updated, sent) <- result.try(restamp_container_batch(
                  core,
                  entry,
                  client_sequence_number,
                ))
                Ok(#(
                  core,
                  compressor,
                  remaining,
                  client_sequence_number + 1,
                  list.append(entries, [updated]),
                  list.append(outbounds, [sent]),
                ))
              }
            }
          _ -> {
            let #(core, next_sequence, restamped, outbound) =
              restamp_in_flight(core, entry, client_sequence_number)
            use outbound <- result.try(
              list.try_map(outbound, fn(outbound) {
                result.map_error(outbound, ContainerOperationFailed)
              }),
            )
            use restamped <- result.try(
              list.try_map(
                list.index_map(restamped, fn(item, index) { #(item, index) }),
                fn(entry) {
                  use sent <- result.try(
                    list.drop(outbound, entry.1)
                    |> list.first
                    |> result.map_error(fn(_) {
                      AckMismatch("resubmit lost a pending outbound operation")
                    }),
                  )
                  pending_submission(
                    core.client_id,
                    client_sequence_number + entry.1,
                    core.last_seen_sequence_number,
                    entry.0,
                    sent,
                  )
                },
              ),
            )
            Ok(#(
              core,
              compressor,
              remaining,
              next_sequence,
              list.append(entries, restamped),
              list.append(outbounds, outbound),
            ))
          }
        }
      },
    ),
  )
  use _ <- result.try(case remaining {
    [] -> Ok(Nil)
    _ -> Error(AckMismatch("pending tree commit has no submission"))
  })

  Ok(#(
    Core(
      ..core,
      compressor: compressor,
      next_client_sequence_number: next_client_sequence_number,
      in_flight: new_in_flight,
    ),
    outbound,
  ))
}

fn resubmitted_batch_id(entry: InFlight) -> String {
  let assert InFlightBatch(
    client_id: original_client,
    client_sequence_number: original_sequence,
    batch_id: batch_id,
    ..,
  ) = entry
  option.unwrap(
    batch_id,
    original_client <> "_[" <> int.to_string(original_sequence) <> "]",
  )
}

fn restamp_container_batch(
  core: Core,
  entry: InFlight,
  csn: Int,
) -> Result(#(InFlight, wire.OutboundOperation), CoreError) {
  use entry <- result.try(case has_ot_pending(entry) {
    True -> refresh_ot_pending(core, entry)
    False -> Ok(entry)
  })
  let assert InFlightBatch(items: items, pending: pending, ..) = entry
  let grouped = list.length(items) > 1
  let batch_id = Some(resubmitted_batch_id(entry))
  let metadata =
    Some(
      json.object(
        list.append(
          [#("batchId", json.string(resubmitted_batch_id(entry)))],
          case grouped {
            True -> [#("groupedOpCount", json.int(list.length(items)))]
            False -> []
          },
        ),
      ),
    )
  let last = list.length(items) - 1
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      grouped,
      metadata,
      list.index_map(items, fn(item, index) {
        let boundary = case grouped, index {
          False, _ -> None
          True, 0 ->
            Some(
              json.object(case batch_id {
                Some(batch_id) -> [
                  #("batch", json.bool(True)),
                  #("batchId", json.string(batch_id)),
                ]
                None -> [#("batch", json.bool(True))]
              }),
            )
          True, index if index == last ->
            Some(json.object([#("batch", json.bool(False))]))
          _, _ -> None
        }
        fluid_container.ContainerMessage(item, index, boundary)
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let pending =
    list.map(pending, fn(item) {
      case item {
        InFlightOperation(
          address: address,
          operation: operation,
          meta: meta,
          ..,
        ) -> InFlightOperation(core.client_id, csn, address, operation, meta)
        InFlightAttach(address: address, snapshot: snapshot, ..) ->
          InFlightAttach(core.client_id, csn, address, snapshot)
        InFlightBatch(items: items, ..) ->
          InFlightBatch(
            core.client_id,
            csn,
            core.last_seen_sequence_number,
            False,
            None,
            items,
            [],
          )
      }
    })
  let updated =
    InFlightBatch(
      core.client_id,
      csn,
      core.last_seen_sequence_number,
      grouped,
      batch_id,
      items,
      pending,
    )
  Ok(#(
    updated,
    wire.OutboundOperation(
      csn,
      core.last_seen_sequence_number,
      "op",
      contents,
      metadata,
    ),
  ))
}

fn resubmit_coalesced_tree_batch(
  core: Core,
  compressor: Option(fluid_ids.Compressor),
  remaining: List(#(String, history.Commit, tree_schema.StoredSchema)),
  entry: InFlight,
  csn: Int,
  last_tree_batch: Bool,
) -> Result(
  #(
    Option(fluid_ids.Compressor),
    List(#(String, history.Commit, tree_schema.StoredSchema)),
    InFlight,
    wire.OutboundOperation,
  ),
  CoreError,
) {
  use entry <- result.try(case has_ot_pending(entry) {
    True -> refresh_ot_pending(core, entry)
    False -> Ok(entry)
  })
  let assert InFlightBatch(items: items, pending: pending, ..) = entry
  use _ <- result.try(seed_requirement(
    list.length(items) == list.length(pending),
    "outbound items do not match pending state",
  ))
  use compressor <- result.try(case compressor {
    Some(compressor) -> Ok(compressor)
    None -> Error(BadBootstrapSeed("tree channel has no document compressor"))
  })
  use #(remaining, rebuilt, tree_count) <- result.try(
    list.try_fold(list.zip(items, pending), #(remaining, [], 0), fn(acc, item) {
      let #(remaining, rebuilt, count) = acc
      use #(remaining, kind, tree) <- result.try(rebuild_pending_tree_item(
        core,
        compressor,
        remaining,
        item.0,
      ))
      Ok(#(
        remaining,
        list.append(rebuilt, [
          #(kind, restamp_resubmitted_in_flight(core, item.1, kind, csn)),
        ]),
        count
          + case tree {
          True -> 1
          False -> 0
        },
      ))
    }),
  )
  use _ <- result.try(case tree_count {
    0 -> Error(AckMismatch("empty pending tree submission"))
    _ -> Ok(Nil)
  })
  let #(compressor, creation) = case last_tree_batch {
    True -> fluid_ids.take_creation_range(compressor)
    False -> #(compressor, None)
  }
  let rebuilt = case creation {
    None -> rebuilt
    Some(range) -> {
      let #(allocations, operations) =
        list.partition(rebuilt, fn(item) {
          case item.0 {
            fluid_container.IdAllocation(_) -> True
            _ -> False
          }
        })
      let kind = fluid_container.IdAllocation(range)
      list.append(allocations, [
        #(
          kind,
          InFlightBatch(
            core.client_id,
            csn,
            core.last_seen_sequence_number,
            False,
            None,
            [kind],
            [],
          ),
        ),
        ..operations
      ])
    }
  }
  let kinds = list.map(rebuilt, fn(item) { item.0 })
  let pending = list.map(rebuilt, fn(item) { item.1 })
  let grouped = list.length(kinds) > 1
  let id = resubmitted_batch_id(entry)
  let batch_id = Some(id)
  let metadata = case grouped {
    True ->
      Some(
        json.object(case batch_id {
          Some(batch_id) -> [
            #("batchId", json.string(batch_id)),
            #("groupedOpCount", json.int(list.length(kinds))),
          ]
          None -> [#("groupedOpCount", json.int(list.length(kinds)))]
        }),
      )
    False -> Some(json.object([#("batchId", json.string(id))]))
  }
  let last = list.length(kinds) - 1
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      grouped,
      metadata,
      list.index_map(kinds, fn(kind, index) {
        let boundary = case grouped, index {
          False, _ -> None
          True, 0 ->
            Some(
              json.object(case batch_id {
                Some(batch_id) -> [
                  #("batch", json.bool(True)),
                  #("batchId", json.string(batch_id)),
                ]
                None -> [#("batch", json.bool(True))]
              }),
            )
          True, index if index == last ->
            Some(json.object([#("batch", json.bool(False))]))
          _, _ -> None
        }
        fluid_container.ContainerMessage(kind, index, boundary)
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let sent =
    wire.OutboundOperation(
      csn,
      core.last_seen_sequence_number,
      "op",
      contents,
      metadata,
    )
  Ok(#(
    Some(compressor),
    remaining,
    InFlightBatch(
      core.client_id,
      csn,
      core.last_seen_sequence_number,
      grouped,
      batch_id,
      kinds,
      pending,
    ),
    sent,
  ))
}

fn restamp_resubmitted_in_flight(
  core: Core,
  entry: InFlight,
  kind: fluid_container.MessageKind,
  csn: Int,
) -> InFlight {
  case entry {
    InFlightBatch(pending: pending, ..) ->
      InFlightBatch(
        core.client_id,
        csn,
        core.last_seen_sequence_number,
        False,
        None,
        [kind],
        list.map(pending, restamp_resubmitted_in_flight(core, _, kind, csn)),
      )
    InFlightOperation(address: address, operation: operation, meta: meta, ..) ->
      InFlightOperation(core.client_id, csn, address, operation, meta)
    InFlightAttach(address: address, snapshot: snapshot, ..) ->
      InFlightAttach(core.client_id, csn, address, snapshot)
  }
}

fn rebuild_pending_tree_item(
  core: Core,
  compressor: fluid_ids.Compressor,
  remaining: List(#(String, history.Commit, tree_schema.StoredSchema)),
  item: fluid_container.MessageKind,
) -> Result(
  #(
    List(#(String, history.Commit, tree_schema.StoredSchema)),
    fluid_container.MessageKind,
    Bool,
  ),
  CoreError,
) {
  case item {
    fluid_container.ChannelOperation(route, contents) -> {
      use address <- result.try(
        fluid_container.route_key(route)
        |> result.map_error(ContainerOperationFailed),
      )
      case dict.get(core.channels, address) {
        Ok(channel.TreeState(_)) -> {
          use #(_, original_revision) <- result.try(
            tree_codec.decode_message_identity(
              json.to_string(contents),
              tree_codec.DecodeContext(tree_codec.Fluid310, compressor),
            )
            |> result.map_error(fn(error) {
              TreeOperationFailed(address, error)
            }),
          )
          use current <- result.try(
            list.find(remaining, fn(entry) {
              entry.0 == address && entry.1.revision == original_revision
            })
            |> result.map_error(fn(_) {
              AckMismatch("pending tree revision is missing after catch-up")
            }),
          )
          use encoded <- result.try(
            tree_runtime.encode_pending_commit_from_schema(
              current.1,
              tree_schema.FixedSchema(current.2),
              compressor,
            )
            |> result.map_error(fn(error) {
              TreeOperationFailed(address, error)
            }),
          )
          Ok(#(
            list.filter(remaining, fn(entry) {
              entry.0 != address || entry.1.revision != original_revision
            }),
            fluid_container.ChannelOperation(route, encoded),
            True,
          ))
        }
        _ -> Ok(#(remaining, item, False))
      }
    }
    _ -> Ok(#(remaining, item, False))
  }
}

fn in_flight_has_tree_items(core: Core, entry: InFlight) -> Bool {
  case entry {
    InFlightBatch(items: items, ..) ->
      list.any(items, fn(item) {
        case item {
          fluid_container.ChannelOperation(route, _) ->
            case fluid_container.route_key(route) {
              Ok(address) ->
                case dict.get(core.channels, address) {
                  Ok(channel.TreeState(_)) -> True
                  _ -> False
                }
              Error(_) -> False
            }
          _ -> False
        }
      })
    _ -> False
  }
}

fn resubmit_tree_batch(
  core: Core,
  compressor: Option(fluid_ids.Compressor),
  remaining: List(#(String, history.Commit, tree_schema.StoredSchema)),
  entry: InFlight,
  csn: Int,
  last_tree_batch: Bool,
) -> Result(
  #(
    Option(fluid_ids.Compressor),
    List(#(String, history.Commit, tree_schema.StoredSchema)),
    InFlight,
    wire.OutboundOperation,
  ),
  CoreError,
) {
  let assert InFlightBatch(items: items, ..) = entry
  use compressor <- result.try(case compressor {
    Some(compressor) -> Ok(compressor)
    None -> Error(BadBootstrapSeed("tree channel has no document compressor"))
  })
  let #(compressor, creation) = case last_tree_batch {
    True -> fluid_ids.take_creation_range(compressor)
    False -> #(compressor, None)
  }
  use #(remaining, rebuilt, tree_count) <- result.try(
    list.try_fold(items, #(remaining, [], 0), fn(acc, item) {
      let #(remaining, rebuilt, count) = acc
      case item {
        fluid_container.ChannelOperation(route, contents) -> {
          use address <- result.try(
            fluid_container.route_key(route)
            |> result.map_error(ContainerOperationFailed),
          )
          use _ <- result.try(tree_channel(core, address))
          use #(_, original_revision) <- result.try(
            tree_codec.decode_message_identity(
              json.to_string(contents),
              tree_codec.DecodeContext(tree_codec.Fluid310, compressor),
            )
            |> result.map_error(fn(error) {
              TreeOperationFailed(address, error)
            }),
          )
          use current <- result.try(
            list.find(remaining, fn(entry) {
              entry.0 == address && entry.1.revision == original_revision
            })
            |> result.map_error(fn(_) {
              AckMismatch("pending tree revision is missing after catch-up")
            }),
          )
          use encoded <- result.try(
            tree_runtime.encode_pending_commit_from_schema(
              current.1,
              tree_schema.FixedSchema(current.2),
              compressor,
            )
            |> result.map_error(fn(error) {
              TreeOperationFailed(address, error)
            }),
          )
          Ok(#(
            list.filter(remaining, fn(entry) {
              entry.0 != address || entry.1.revision != original_revision
            }),
            list.append(rebuilt, [
              fluid_container.ChannelOperation(route, encoded),
            ]),
            count + 1,
          ))
        }
        _ -> Ok(#(remaining, list.append(rebuilt, [item]), count))
      }
    }),
  )
  use _ <- result.try(case tree_count {
    0 -> Error(AckMismatch("empty pending tree submission"))
    _ -> Ok(Nil)
  })
  let rebuilt = case creation {
    None -> rebuilt
    Some(range) -> {
      let #(allocations, operations) =
        list.partition(rebuilt, fn(item) {
          case item {
            fluid_container.IdAllocation(_) -> True
            _ -> False
          }
        })
      list.append(allocations, [
        fluid_container.IdAllocation(range),
        ..operations
      ])
    }
  }
  let grouped = list.length(rebuilt) > 1
  let id = resubmitted_batch_id(entry)
  let batch_id = Some(id)
  let metadata = case grouped {
    True ->
      Some(
        json.object(case batch_id {
          Some(batch_id) -> [
            #("batchId", json.string(batch_id)),
            #("groupedOpCount", json.int(list.length(rebuilt))),
          ]
          None -> [#("groupedOpCount", json.int(list.length(rebuilt)))]
        }),
      )
    False -> Some(json.object([#("batchId", json.string(id))]))
  }
  let last = list.length(rebuilt) - 1
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      grouped,
      metadata,
      list.index_map(rebuilt, fn(item, index) {
        let boundary = case grouped, index {
          False, _ -> None
          True, 0 ->
            Some(
              json.object(case batch_id {
                Some(batch_id) -> [
                  #("batch", json.bool(True)),
                  #("batchId", json.string(batch_id)),
                ]
                None -> [#("batch", json.bool(True))]
              }),
            )
          True, index if index == last ->
            Some(json.object([#("batch", json.bool(False))]))
          _, _ -> None
        }
        fluid_container.ContainerMessage(item, index, boundary)
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let sent =
    wire.OutboundOperation(
      csn,
      core.last_seen_sequence_number,
      "op",
      contents,
      metadata,
    )
  Ok(#(
    Some(compressor),
    remaining,
    InFlightBatch(
      core.client_id,
      csn,
      core.last_seen_sequence_number,
      grouped,
      batch_id,
      rebuilt,
      [],
    ),
    sent,
  ))
}

fn restamp_in_flight(
  core: Core,
  entry: InFlight,
  client_sequence_number: Int,
) -> #(
  Core,
  Int,
  List(InFlight),
  List(Result(wire.OutboundOperation, fluid_container.ContainerError)),
) {
  case entry {
    InFlightBatch(pending: [item], ..) -> {
      let #(core, next, pending, outbound) =
        restamp_in_flight(core, item, client_sequence_number)
      let id = resubmitted_batch_id(entry)
      let outbound =
        list.map(outbound, fn(operation) {
          result.map(operation, fn(operation) {
            wire.OutboundOperation(
              ..operation,
              metadata: Some(json.object([#("batchId", json.string(id))])),
            )
          })
        })
      #(core, next, pending, outbound)
    }
    InFlightBatch(..) -> #(core, client_sequence_number, [entry], [])
    InFlightOperation(
      address: address,
      operation: channel.TaskManagerOperation(operation),
      meta: meta,
      ..,
    ) ->
      restamp_task_manager(
        core,
        address,
        operation,
        meta,
        client_sequence_number,
      )
    InFlightOperation(
      address: address,
      operation: channel.DirectoryOperation(operation, message_id),
      ..,
    ) ->
      restamp_directory(
        core,
        address,
        operation,
        message_id,
        client_sequence_number,
      )
    InFlightOperation(address: address, operation: operation, meta: meta, ..) ->
      case current_send_operation(core, address, operation) {
        Error(error) -> #(core, client_sequence_number, [entry], [Error(error)])
        Ok(operation) -> #(
          core,
          client_sequence_number + 1,
          [
            InFlightOperation(
              client_id: core.client_id,
              client_sequence_number: client_sequence_number,
              address: address,
              operation: operation,
              meta: meta,
            ),
          ],
          [
            wire_op.outbound_channel_operation(
              address: address,
              client_sequence_number: client_sequence_number,
              reference_sequence_number: core.last_seen_sequence_number,
              operation: operation,
            ),
          ],
        )
      }
    InFlightAttach(address: address, snapshot: snapshot, ..) -> #(
      core,
      client_sequence_number + 1,
      [
        InFlightAttach(
          client_id: core.client_id,
          client_sequence_number: client_sequence_number,
          address: address,
          snapshot: snapshot,
        ),
      ],
      [
        wire_op.outbound_attach_operation(
          address: address,
          client_sequence_number: client_sequence_number,
          reference_sequence_number: core.last_seen_sequence_number,
          snapshot: snapshot,
        ),
      ],
    )
  }
}

fn restamp_task_manager(
  core: Core,
  address: String,
  operation: task_manager_kernel.TaskManagerOperation,
  meta: channel.LocalOperationMeta,
  client_sequence_number: Int,
) -> #(
  Core,
  Int,
  List(InFlight),
  List(Result(wire.OutboundOperation, fluid_container.ContainerError)),
) {
  case meta, dict.get(core.channels, address) {
    channel.TaskManagerMeta(message_id), Ok(channel.TaskManagerState(kernel)) -> {
      case
        task_manager_kernel.resubmit(
          kernel,
          operation,
          message_id,
          client_sequence_number,
        )
      {
        Ok(#(kernel, Some(next_operation), Some(pending))) -> {
          let next_channel_operation =
            channel.TaskManagerOperation(next_operation)
          let next_meta = channel.TaskManagerMeta(pending.message_id)
          let core =
            put_attached_channel(
              core,
              address,
              channel.TaskManagerState(kernel),
            )
          #(
            core,
            client_sequence_number + 1,
            [
              InFlightOperation(
                client_id: core.client_id,
                client_sequence_number: client_sequence_number,
                address: address,
                operation: next_channel_operation,
                meta: next_meta,
              ),
            ],
            [
              wire_op.outbound_channel_operation(
                address: address,
                client_sequence_number: client_sequence_number,
                reference_sequence_number: core.last_seen_sequence_number,
                operation: next_channel_operation,
              ),
            ],
          )
        }
        Ok(#(kernel, None, None)) -> {
          let core =
            put_attached_channel(
              core,
              address,
              channel.TaskManagerState(kernel),
            )
          #(core, client_sequence_number, [], [])
        }
        // The kernel reports an operation without its pending record, or the
        // reverse. The runtime drops the resubmit, because it cannot stamp an
        // operation that it cannot match to an ack later. The operation was
        // never acked, so no committed data is lost.
        Ok(#(_, _, _)) -> #(core, client_sequence_number, [], [])
        // The kernel refused the resubmit. The runtime drops the operation for
        // the same reason.
        Error(_) -> #(core, client_sequence_number, [], [])
      }
    }
    // The channel is gone, or the in-flight entry carries metadata of another
    // kernel. There is nothing to stamp again.
    _, _ -> #(core, client_sequence_number, [], [])
  }
}

/// Stamp a directory operation again on a reconnect.
/// `directory_kernel.resubmit` filters the operation against the current live
/// instance of its target path. A `Some` result means that the runtime sends
/// the operation again, and the kernel can have rewritten it, because a
/// resubmit of a create adds the creator id of this client again. A `None`
/// result means that the target instance no longer exists. The runtime drops
/// the operation, and the kernel removes its pending entry.
fn restamp_directory(
  core: Core,
  address: String,
  operation: directory_kernel.DirectoryOperation,
  message_id: Int,
  client_sequence_number: Int,
) -> #(
  Core,
  Int,
  List(InFlight),
  List(Result(wire.OutboundOperation, fluid_container.ContainerError)),
) {
  case dict.get(core.channels, address) {
    Ok(channel.DirectoryState(kernel)) -> {
      let self = client_id_to_int(core.client_id)
      let #(kernel, maybe_operation) =
        directory_kernel.resubmit(kernel, operation, message_id, self)
      let core =
        put_attached_channel(core, address, channel.DirectoryState(kernel))
      case maybe_operation {
        Some(next_operation) -> {
          let next_channel_operation =
            channel.DirectoryOperation(next_operation, message_id)
          #(
            core,
            client_sequence_number + 1,
            [
              InFlightOperation(
                client_id: core.client_id,
                client_sequence_number: client_sequence_number,
                address: address,
                operation: next_channel_operation,
                meta: channel.DirectoryMeta(message_id),
              ),
            ],
            [
              wire_op.outbound_channel_operation(
                address: address,
                client_sequence_number: client_sequence_number,
                reference_sequence_number: core.last_seen_sequence_number,
                operation: next_channel_operation,
              ),
            ],
          )
        }
        None -> #(core, client_sequence_number, [], [])
      }
    }
    // The channel is gone, or the address now names another kernel. There is
    // nothing to stamp again.
    _ -> #(core, client_sequence_number, [], [])
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Inbound
// ─────────────────────────────────────────────────────────────────────────────

pub fn handle_sequenced(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
) -> Result(#(Core, Ingested), CoreError) {
  handle_envelope(core, wire.SequencedEnvelope(msg, None))
}

pub fn handle_envelope(
  core: Core,
  envelope: wire.SequencedEnvelope,
) -> Result(#(Core, Ingested), CoreError) {
  use _ <- result.try(require_no_tree_transaction(core, "remote operation"))
  let msg = envelope.message
  let next = core.last_seen_sequence_number + 1
  case msg.sequence_number {
    sequence_number if sequence_number < next ->
      Ok(#(core, Ingested([], [], [], None, [])))
    sequence_number if sequence_number > next -> {
      let request = case core.out_of_order {
        [] -> Some(core.last_seen_sequence_number)
        _ -> None
      }
      let core =
        Core(..core, out_of_order: buffer_insert(core.out_of_order, envelope))
      Ok(#(core, Ingested([], [], [], request, [])))
    }
    _ -> {
      use #(core, events, resolutions, runtime_events) <- result.try(apply_one(
        core,
        envelope,
      ))
      use #(core, drained, drained_resolutions, drained_runtime_events) <- result.try(
        drain_buffer(core),
      )
      // A single-in-flight kernel (json0 or rich text) may have promoted a
      // buffered operation to the wire while acking its own operation; collect
      // and stamp those now, after every operation in this batch has been
      // applied and rebased.
      use #(core, outbound) <- result.try(collect_released_operations(core))
      Ok(#(
        core,
        Ingested(
          events: list.append(events, drained),
          resolutions: list.append(resolutions, drained_resolutions),
          runtime_events: list.append(runtime_events, drained_runtime_events),
          request_operations_from: None,
          outbound: outbound,
        ),
      ))
    }
  }
}

/// After a sequenced batch, take every follow-up operation that a channel
/// released for the actor loop to submit. The function gives each operation a
/// new CSN and an in-flight entry, so that the usual ack path reclaims it. Two
/// sources fill this list:
///
///   1. The `owed` buffer of each channel, which any branch of
///      `channel.apply_remote` can fill by returning owed operations. One
///      example is a consensus `Accept` operation.
///   2. The buffer promotion of the one-operation-in-flight kernels, which are
///      json0 and rich text. `channel.take_outbound` gives those operations.
///
/// The function returns the stamped outbound operations in channel order. In
/// each channel, the owed operations come before the operations from the kernel
/// buffer.
fn collect_released_operations(
  core: Core,
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  list.try_fold(core.channel_order, #(core, []), fn(acc, address) {
    let #(core, outs) = acc
    use #(core, owed_outs) <- result.try(drain_owed(core, address))
    use #(core, kernel_outs) <- result.try(drain_kernel_outbound(core, address))
    Ok(#(core, list.append(outs, list.append(owed_outs, kernel_outs))))
  })
}

/// Take every operation from the `owed` buffer of one channel, and stamp each
/// one.
fn drain_owed(
  core: Core,
  address: String,
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  case dict.get(core.owed, address) {
    Ok([_, ..] as operations) -> {
      let core = Core(..core, owed: dict.delete(core.owed, address))
      list.try_fold(operations, #(core, []), fn(acc, operation) {
        let #(core, outs) = acc
        use #(core, out) <- result.try(stamp_outbound(core, address, operation))
        Ok(#(core, list.append(outs, [out])))
      })
    }
    _ -> Ok(#(core, []))
  }
}

/// Take the promoted buffer of a one-operation-in-flight kernel, for one
/// channel, and stamp the operation.
fn drain_kernel_outbound(
  core: Core,
  address: String,
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  case dict.get(core.channels, address) {
    Error(_) -> Ok(#(core, []))
    Ok(state) ->
      case channel.take_outbound(state) {
        #(_, None) -> Ok(#(core, []))
        #(state, Some(operation)) -> {
          let core =
            Core(..core, channels: dict.insert(core.channels, address, state))
          use #(core, out) <- result.try(stamp_outbound(
            core,
            address,
            operation,
          ))
          Ok(#(core, [out]))
        }
      }
  }
}

/// Give a released operation a new CSN, record an in-flight entry so that the
/// usual ack path reclaims it, and build its outbound wire operation.
fn stamp_outbound(
  core: Core,
  address: String,
  operation: channel.ChannelOperation,
) -> Result(#(Core, wire.OutboundOperation), CoreError) {
  use operation <- result.try(
    current_send_operation(core, address, operation)
    |> result.map_error(ContainerOperationFailed),
  )
  let client_sequence_number = core.next_client_sequence_number
  use outbound <- result.try(
    wire_op.outbound_channel_operation(
      address: address,
      client_sequence_number: client_sequence_number,
      reference_sequence_number: core.last_seen_sequence_number,
      operation: operation,
    )
    |> result.map_error(ContainerOperationFailed),
  )
  use pending <- result.try(pending_submission(
    core.client_id,
    client_sequence_number,
    core.last_seen_sequence_number,
    InFlightOperation(
      core.client_id,
      client_sequence_number,
      address,
      operation,
      channel.NoMeta,
    ),
    outbound,
  ))
  let core =
    Core(
      ..core,
      next_client_sequence_number: client_sequence_number + 1,
      in_flight: list.append(core.in_flight, [
        pending,
      ]),
    )
  Ok(#(core, outbound))
}

fn current_send_operation(
  core: Core,
  address: String,
  operation: channel.ChannelOperation,
) -> Result(channel.ChannelOperation, fluid_container.ContainerError) {
  case operation {
    channel.JsonOtOperation(_) | channel.RichTextOtOperation(_) -> {
      use state <- result.try(
        dict.get(core.channels, address)
        |> result.replace_error(fluid_container.MalformedMessage(
          address,
          "OT channel is missing",
        )),
      )
      channel.send_operation(state, operation, core.last_seen_sequence_number)
      |> result.map_error(fn(detail) {
        fluid_container.MalformedMessage(address, detail)
      })
    }
    _ -> Ok(operation)
  }
}

fn pending_submission(
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  pending: InFlight,
  outbound: wire.OutboundOperation,
) -> Result(InFlight, CoreError) {
  use batch <- result.try(
    fluid_container.decode(outbound.contents, outbound.metadata)
    |> result.map_error(ContainerOperationFailed),
  )
  case batch {
    fluid_container.DecodedBatch(
      False,
      metadata,
      [fluid_container.ContainerMessage(kind, 0, _)],
    ) -> {
      use batch_id <- result.try(case metadata {
        None -> Ok(None)
        Some(metadata) ->
          json.parse(json.to_string(metadata), {
            use id <- decode.field("batchId", decode.string)
            decode.success(Some(id))
          })
          |> result.map_error(fn(_) {
            AckMismatch("invalid singleton batch identity")
          })
      })
      Ok(
        InFlightBatch(
          client_id,
          client_sequence_number,
          reference_sequence_number,
          False,
          batch_id,
          [kind],
          [pending],
        ),
      )
    }
    _ -> Error(AckMismatch("singleton outbound is not one outer operation"))
  }
}

fn apply_one(
  core: Core,
  envelope: wire.SequencedEnvelope,
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(RuntimeEvent),
  ),
  CoreError,
) {
  case core.recovery_replay {
    None -> apply_one_state(core, envelope)
    Some(RecoveryReplay(sequenced, authoring_points)) -> {
      use
        #(
          sequenced,
          sequenced_events,
          sequenced_resolutions,
          sequenced_runtime_events,
        )
      <- result.try(apply_one_state(
        Core(..sequenced, reconnect_barrier: core.reconnect_barrier),
        envelope,
      ))
      case core.in_flight == [] {
        True ->
          Ok(#(
            Core(..sequenced, out_of_order: core.out_of_order),
            sequenced_events,
            sequenced_resolutions,
            sequenced_runtime_events,
          ))
        False -> {
          use #(core, events, resolutions, runtime_events) <- result.try(
            apply_one_state(core, envelope),
          )
          case core.in_flight == [] {
            True ->
              Ok(#(
                Core(
                  ..sequenced,
                  out_of_order: core.out_of_order,
                  reconnect_barrier: core.reconnect_barrier,
                ),
                events,
                resolutions,
                runtime_events,
              ))
            False ->
              Ok(#(
                Core(
                  ..core,
                  recovery_replay: Some(RecoveryReplay(
                    sequenced,
                    dict.insert(
                      authoring_points,
                      core.last_seen_sequence_number,
                      Core(..core, recovery_replay: None, out_of_order: []),
                    ),
                  )),
                ),
                events,
                resolutions,
                runtime_events,
              ))
          }
        }
      }
    }
  }
}

fn apply_one_state(
  core: Core,
  envelope: wire.SequencedEnvelope,
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(RuntimeEvent),
  ),
  CoreError,
) {
  let msg = envelope.message
  let before = core
  use _ <- result.try(
    case
      msg.minimum_sequence_number >= core.minimum_sequence_number
      && msg.minimum_sequence_number <= msg.sequence_number
    {
      True -> Ok(Nil)
      False -> Error(HistoryGap("minimum sequence number regresses"))
    },
  )
  use normalized <- result.try(
    fluid_inbound.step(core.inbound, envelope)
    |> result.map_error(fn(error) {
      InboundFailed(msg.client_id, msg.sequence_number, error)
    }),
  )
  let fluid_inbound.Step(inbound, payload) = normalized
  let core =
    Core(
      ..core,
      last_seen_sequence_number: msg.sequence_number,
      inbound: inbound,
    )
  use _ <- result.try(case core.persistence, payload {
    Some(summary), fluid_inbound.Complete(representative, _) ->
      fluid_document.check_batch(summary, representative)
      |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) })
    _, _ -> Ok(Nil)
  })
  use #(core, events, resolutions, runtime_events) <- result.try(case payload {
    fluid_inbound.Incomplete -> Ok(#(core, [], [], []))
    fluid_inbound.Complete(representative, batch) ->
      handle_operation(core, representative, batch)
    fluid_inbound.NonOperation ->
      case msg.message_type {
        "join" -> without_runtime_events(handle_join(core, msg))
        "leave" -> without_runtime_events(handle_leave(core, msg))
        "summarize" ->
          Ok(
            #(core, [], [], [
              SummaryProposalSequenced(
                msg.client_id,
                msg.client_sequence_number,
                msg.sequence_number,
              ),
            ]),
          )
        "summaryAck" | "summaryNack" -> apply_summary_response(core, msg)
        "noop" | "noClient" -> Ok(#(core, [], [], []))
        _ -> Error(BadOperationContents(msg.sequence_number))
      }
  })
  let core = case msg.message_type, system_payload(msg.data, decode.string) {
    "leave", Ok(client_id) ->
      Core(
        ..core,
        inbound: fluid_inbound.remove_client(core.inbound, client_id),
      )
    _, _ -> core
  }
  use core <- result.try(advance_tree_positions(core, msg.sequence_number))
  use core <- result.try(sync_tree_checkouts(core))
  use tree_events <- result.try(case payload {
    fluid_inbound.Complete(_, batch) -> tree_change_events(before, core, batch)
    _ -> Ok([])
  })
  let normalized = fluid_inbound.Step(core.inbound, payload)
  use persistence <- result.try(case core.persistence {
    Some(summary) ->
      fluid_document.advance_inbound(summary, envelope, normalized)
      |> result.map(Some)
      |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) })
    None -> Ok(None)
  })
  Ok(#(
    Core(
      ..core,
      minimum_sequence_number: msg.minimum_sequence_number,
      persistence:,
    ),
    list.append(
      events,
      list.filter(tree_events, fn(event) { !list.contains(events, event) }),
    ),
    resolutions,
    runtime_events,
  ))
}

fn tree_change_events(
  before: Core,
  after: Core,
  batch: fluid_container.DecodedBatch,
) -> Result(List(#(String, ChannelEvent)), CoreError) {
  use affected <- result.try(
    list.try_fold(batch.messages, dict.new(), fn(affected, message) {
      case message.kind {
        fluid_container.ChannelOperation(route, _) -> {
          use address <- result.try(
            fluid_container.route_key(route)
            |> result.map_error(ContainerOperationFailed),
          )
          Ok(dict.insert(affected, address, Nil))
        }
        _ -> Ok(affected)
      }
    }),
  )
  // Position advancement does not change content. Compare routed channels only.
  let addresses =
    list.filter(after.channel_order, fn(address) {
      dict.has_key(affected, address)
    })
  list.try_fold(addresses, [], fn(events, address) {
    case dict.get(before.channels, address), dict.get(after.channels, address) {
      Ok(channel.TreeState(previous)), Ok(channel.TreeState(current)) -> {
        let schema_events = case
          tree_kernel.stored_schema(previous)
          == tree_kernel.stored_schema(current)
        {
          True -> []
          False -> [
            #(address, channel.TreeEvent(tree_kernel.SchemaChanged(False))),
          ]
        }
        use old <- result.try(
          tree_kernel.read(previous, [])
          |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
        )
        use new <- result.try(
          tree_kernel.read(current, [])
          |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
        )
        let tree_events = case old == new {
          True -> []
          False -> [
            #(address, channel.TreeEvent(tree_kernel.TreeChanged(False))),
          ]
        }
        Ok(
          events
          |> list.append(schema_events)
          |> list.append(tree_events),
        )
      }
      _, _ -> Ok(events)
    }
  })
}

fn advance_tree_positions(
  core: Core,
  sequence_number: Int,
) -> Result(Core, CoreError) {
  list.try_fold(core.channel_order, core, fn(core, address) {
    case dict.get(core.channels, address) {
      Ok(channel.TreeState(state)) -> {
        use state <- result.try(
          tree_kernel.advance_processed(state, sequence_number)
          |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
        )
        Ok(
          Core(
            ..core,
            channels: dict.insert(
              core.channels,
              address,
              channel.TreeState(state),
            ),
          ),
        )
      }
      _ -> Ok(core)
    }
  })
}

fn without_runtime_events(
  outcome: Result(
    #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
    CoreError,
  ),
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(RuntimeEvent),
  ),
  CoreError,
) {
  result.map(outcome, fn(outcome) {
    let #(core, events, resolutions) = outcome
    #(core, events, resolutions, [])
  })
}

fn apply_summary_response(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(RuntimeEvent),
  ),
  CoreError,
) {
  case wire_summary.decode_message(msg.message_type, msg.contents) {
    Error(Nil) -> Error(BadOperationContents(msg.sequence_number))
    Ok(wire_summary.Ack(proposal_sequence_number, version_id)) -> {
      let core = case
        proposal_sequence_number >= core.last_summary_sequence_number
      {
        True ->
          Core(
            ..core,
            last_summary_sequence_number: proposal_sequence_number,
            summary_head: Some(version_id),
          )
        False -> core
      }
      Ok(
        #(core, [], [], [SummaryPublished(proposal_sequence_number, version_id)]),
      )
    }
    Ok(wire_summary.Nack(proposal_sequence_number, reason)) ->
      Ok(#(core, [], [], [SummaryRejected(proposal_sequence_number, reason)]))
  }
}

/// Apply a sequenced membership join, which is a `"join"` system message, by
/// adding the client that arrived to the roster. No kernel needs this message,
/// and a `"leave"` message differs there. A join only makes the quorum larger,
/// for the operations that sequence *after* it, and a pact that is already
/// pending froze its signoff list when it sequenced.
///
/// The payload of a join is an object, `{"clientId": …, "detail": {…}}`. The
/// payload of a leave is a bare string. The two system messages do not share one
/// shape.
fn handle_join(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  case system_payload(msg.data, decode.at(["clientId"], decode.string)) {
    Error(Nil) ->
      case core.compressor {
        Some(_) -> Error(BadOperationContents(msg.sequence_number))
        None -> Ok(#(core, [], []))
      }
    Ok(joining_client_id) ->
      Ok(
        #(
          Core(
            ..core,
            reconnect_barrier: case core.reconnect_barrier {
              Some(barrier) if joining_client_id == core.client_id ->
                Some(ReconnectBarrier(..barrier, new_joined: True))
              other -> other
            },
            members: set.insert(
              core.members,
              client_id_to_int(joining_client_id),
            ),
          ),
          [],
          [],
        ),
      )
  }
}

/// Apply a sequenced membership leave, which is a `"leave"` system message, by
/// sending the client that left to every attached channel. The server gives the
/// leave a sequence number and carries the id of that client in `data`. Every
/// replica thus settles the per-client kernel state deterministically at the
/// same `leave_sequence_number` value. That state is the queue jobs that a
/// kernel releases again, and the consensus signoffs that it removes. A channel
/// with no membership behaviour does nothing. A routed tree document rejects
/// a malformed payload. Native map documents retain their existing behavior.
fn handle_leave(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  case system_payload(msg.data, decode.string) {
    Error(Nil) ->
      case core.compressor {
        Some(_) -> Error(BadOperationContents(msg.sequence_number))
        None -> Ok(#(core, [], []))
      }
    Ok(leaving_client_id) -> {
      let client_int = client_id_to_int(leaving_client_id)
      let core =
        Core(
          ..core,
          reconnect_barrier: case core.reconnect_barrier {
            Some(barrier) ->
              Some(
                ReconnectBarrier(
                  ..barrier,
                  previous_clients: list.filter(
                    barrier.previous_clients,
                    fn(id) { id != leaving_client_id },
                  ),
                ),
              )
            None -> None
          },
          members: set.delete(core.members, client_int),
        )
      let #(core, events) =
        list.fold(core.channel_order, #(core, []), fn(acc, address) {
          let #(core, events) = acc
          case dict.get(core.channels, address) {
            Error(_) -> acc
            Ok(state) -> {
              let #(state, channel_events) =
                channel.on_leave(state, client_int, msg.sequence_number)
              #(
                put_attached_channel(core, address, state),
                list.append(events, tag_events(address, channel_events)),
              )
            }
          }
        })
      Ok(#(core, events, []))
    }
  }
}

/// Decode the payload of a system message. The server carries such a payload in
/// `data`, as JSON *text*, and `contents` is null on those messages. This
/// function parses the string and does not read `contents`. The caller decides
/// whether a malformed payload stops the document.
fn system_payload(
  data: Option(String),
  decoder: decode.Decoder(a),
) -> Result(a, Nil) {
  case data {
    None -> Error(Nil)
    Some(text) -> json.parse(text, decoder) |> result.replace_error(Nil)
  }
}

fn drain_buffer(
  core: Core,
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(RuntimeEvent),
  ),
  CoreError,
) {
  case core.out_of_order {
    [head, ..rest]
      if head.message.sequence_number <= core.last_seen_sequence_number
    -> drain_buffer(Core(..core, out_of_order: rest))
    [head, ..rest]
      if head.message.sequence_number == core.last_seen_sequence_number + 1
    -> {
      use #(core, events, resolutions, runtime_events) <- result.try(apply_one(
        Core(..core, out_of_order: rest),
        head,
      ))
      use #(core, more, more_resolutions, more_runtime_events) <- result.try(
        drain_buffer(core),
      )
      Ok(#(
        core,
        list.append(events, more),
        list.append(resolutions, more_resolutions),
        list.append(runtime_events, more_runtime_events),
      ))
    }
    _ -> Ok(#(core, [], [], []))
  }
}

fn buffer_insert(
  buffer: List(wire.SequencedEnvelope),
  envelope: wire.SequencedEnvelope,
) -> List(wire.SequencedEnvelope) {
  case buffer {
    [] -> [envelope]
    [head, ..rest] ->
      case
        int.compare(
          envelope.message.sequence_number,
          head.message.sequence_number,
        )
      {
        order.Lt -> [envelope, ..buffer]
        order.Eq -> buffer
        order.Gt -> [head, ..buffer_insert(rest, envelope)]
      }
  }
}

fn handle_operation(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
  batch: fluid_container.DecodedBatch,
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(#(String, Resolution)),
    List(RuntimeEvent),
  ),
  CoreError,
) {
  use actual_id <- result.try(case batch.metadata {
    None -> Ok(None)
    Some(value) ->
      json.parse(json.to_string(value), {
        use id <- decode.optional_field(
          "batchId",
          None,
          decode.map(decode.string, Some),
        )
        decode.success(id)
      })
      |> result.map_error(fn(_) { AckMismatch("invalid outer batch identity") })
  })
  use core <- result.try(recover_resubmission(core, msg, batch, actual_id))
  let own = is_own_operation(core, msg.client_id)
  use _ <- result.try(case own, core.in_flight {
    True,
      [
        InFlightBatch(
          client_id: client_id,
          client_sequence_number: csn,
          reference_sequence_number: rsn,
          grouped: grouped,
          batch_id: batch_id,
          items: items,
          pending: _,
        ),
        ..
      ]
    -> {
      let actual = list.map(batch.messages, fn(item) { item.kind })
      use same_items <- result.try(same_batch_items(core, actual, items))
      case
        msg.client_id == Some(client_id)
        && msg.client_sequence_number == csn
        && msg.reference_sequence_number == rsn
        && batch.grouped == grouped
        && actual_id == batch_id
        && same_items
      {
        True -> Ok(Nil)
        False ->
          Error(AckMismatch("outer submission does not match pending items"))
      }
    }
    True, [_, ..] ->
      Error(AckMismatch("own pending entry is not an outer submission"))
    True, [] -> Error(AckMismatch("own outer submission has no pending entry"))
    False, _ -> Ok(Nil)
  })
  use #(candidate, events, resolutions, _, runtime_events) <- result.try(
    list.try_fold(
      batch.messages,
      #(core, [], [], dict.new(), []),
      fn(acc, message) {
        let #(core, events, resolutions, ordinals, runtime_events) = acc
        let before = core
        use #(core, more_events, more_resolutions) <- result.try(
          case message.kind {
            fluid_container.ChannelOperation(route, contents) -> {
              use address <- result.try(
                fluid_container.route_key(route)
                |> result.map_error(ContainerOperationFailed),
              )
              case dict.get(core.channels, address) {
                Ok(channel.TreeState(state)) -> {
                  use compressor <- result.try(case core.compressor {
                    Some(value) -> Ok(value)
                    None ->
                      Error(BadBootstrapSeed(
                        "tree channel has no document compressor",
                      ))
                  })
                  use context <- result.try(handle_context(address))
                  use contents <- result.try(
                    handle.bind_serialized_references(contents, context)
                    |> result.map_error(fn(error) {
                      TreeOperationFailed(
                        address,
                        tree_types.CorruptData("message", string.inspect(error)),
                      )
                    }),
                  )
                  use #(commit, _) <- result.try(
                    tree_runtime.decode_sequenced_message(
                      json.to_string(contents),
                      state,
                      msg.reference_sequence_number,
                      compressor,
                    )
                    |> result.map_error(fn(error) {
                      TreeOperationFailed(address, error)
                    }),
                  )
                  use _ <- result.try(
                    case
                      !own
                      && commit.originator
                      == fluid_ids.local_session(compressor)
                    {
                      True ->
                        Error(AckMismatch(
                          "local tree commit requires its own transport submission",
                        ))
                      False -> Ok(Nil)
                    },
                  )
                  let ordinal = dict.get(ordinals, address) |> result.unwrap(0)
                  let pending_local =
                    own
                    && list.any(
                      tree_kernel.history_view(state).pending,
                      fn(pending) { pending.revision == commit.revision },
                    )
                  // Read the rebased pending outcome before acknowledgement trims history.
                  use commit_events <- result.try(tree_commit_events(
                    address,
                    state,
                    commit,
                    own,
                    pending_local,
                  ))
                  use #(state, changes, compressor) <- result.try(
                    tree_runtime.receive_commit(
                      state,
                      commit,
                      tree_types.SequencePoint(msg.sequence_number, ordinal),
                      msg.reference_sequence_number,
                      msg.minimum_sequence_number,
                      compressor,
                    )
                    |> result.map_error(fn(error) {
                      TreeOperationFailed(address, error)
                    }),
                  )
                  Ok(
                    #(
                      Core(
                        ..core,
                        channels: dict.insert(
                          core.channels,
                          address,
                          channel.TreeState(state),
                        ),
                        compressor: Some(compressor),
                      ),
                      list.append(commit_events, case changes.array_changed {
                        True ->
                          list.map(changes.events, fn(event) {
                            #(address, channel.TreeEvent(event))
                          })
                        False -> []
                      }),
                      [],
                    ),
                  )
                }
                _ -> {
                  use operation <- result.try(
                    wire_op.decode_channel_message(message.kind)
                    |> result.map_error(ContainerOperationFailed),
                  )
                  handle_channel_operation(
                    core,
                    msg,
                    message.index_in_batch,
                    operation,
                  )
                }
              }
            }
            fluid_container.ChannelAttach(route, type_name, _) -> {
              use operation <- result.try(case type_name {
                "https://graph.microsoft.com/types/tree" -> {
                  use compressor <- result.try(
                    core.compressor
                    |> option.to_result(BadBootstrapSeed(
                      "tree attach requires a document compressor",
                    )),
                  )
                  use view_id <- result.try(attachment_view_id(core, route))
                  wire_op.decode_channel_message_with_context(
                    message.kind,
                    compressor,
                    view_id,
                    "/" <> fluid_summary.encode_component(route.data_store_id),
                    msg.sequence_number,
                    msg.minimum_sequence_number,
                  )
                  |> result.map_error(ContainerOperationFailed)
                }
                _ ->
                  wire_op.decode_channel_message(message.kind)
                  |> result.map_error(ContainerOperationFailed)
              })
              handle_channel_operation(
                core,
                msg,
                message.index_in_batch,
                operation,
              )
            }
            fluid_container.DatastoreAlias(datastore, alias) -> {
              use _ <- result.try(seed_requirement(
                result.is_ok(
                  fluid_container.route_key(fluid_container.Route(alias, "root")),
                ),
                "invalid datastore alias",
              ))
              let available = alias_available(core, datastore, alias)
              Ok(
                #(
                  Core(
                    ..core,
                    routing: case available {
                      True ->
                        Routing(
                          ..core.routing,
                          aliases: dict.insert(
                            core.routing.aliases,
                            alias,
                            datastore,
                          ),
                        )
                      False -> core.routing
                    },
                    alias_claims: case own, available {
                      True, False -> dict.delete(core.alias_claims, datastore)
                      _, _ -> core.alias_claims
                    },
                  ),
                  [],
                  [],
                ),
              )
            }
            fluid_container.DatastoreAttach(datastore, contents) -> {
              use #(package_path, channels) <- result.try(case core.compressor {
                None ->
                  wire_op.decode_datastore_attach(contents)
                  |> result.map_error(ContainerOperationFailed)
                Some(compressor) -> {
                  use view_id <- result.try(attachment_view_id(
                    core,
                    fluid_container.Route(datastore, "root"),
                  ))
                  wire_op.decode_datastore_attach_with_context(
                    contents,
                    compressor,
                    view_id,
                    "/" <> fluid_summary.encode_component(datastore),
                    msg.sequence_number,
                    msg.minimum_sequence_number,
                  )
                  |> result.map_error(ContainerOperationFailed)
                }
              })
              case
                is_own_operation(core, msg.client_id),
                dict.get(core.local_datastores, datastore)
              {
                True, Ok(local) -> {
                  use _ <- result.try(seed_requirement(
                    dict.get(core.routing.datastores, datastore)
                      == Ok(local.package_path)
                      && package_path == local.package_path,
                    "own datastore attach does not match the prepared store",
                  ))
                  Ok(#(core, [], []))
                }
                _, _ -> {
                  use _ <- result.try(seed_requirement(
                    result.is_ok(
                      fluid_container.route_key(fluid_container.Route(
                        datastore,
                        "root",
                      )),
                    )
                      && !dict.has_key(core.routing.datastores, datastore)
                      && !dict.has_key(core.routing.aliases, datastore),
                    "invalid or duplicate datastore identity",
                  ))
                  let candidate =
                    Core(
                      ..core,
                      routing: Routing(
                        ..core.routing,
                        datastores: dict.insert(
                          core.routing.datastores,
                          datastore,
                          package_path,
                        ),
                      ),
                    )
                  use candidate <- result.try(
                    list.try_fold(channels, candidate, fn(candidate, entry) {
                      use address <- result.try(
                        fluid_container.route_key(fluid_container.Route(
                          datastore,
                          entry.0,
                        ))
                        |> result.map_error(ContainerOperationFailed),
                      )
                      use #(candidate, _, _) <- result.try(remote_attach(
                        candidate,
                        msg.sequence_number,
                        address,
                        entry.1,
                      ))
                      Ok(candidate)
                    }),
                  )
                  Ok(#(candidate, [], []))
                }
              }
            }
            fluid_container.IdAllocation(range) -> {
              use compressor <- result.try(case core.compressor {
                Some(value) -> Ok(value)
                None ->
                  Error(BadBootstrapSeed(
                    "id allocation requires a document compressor",
                  ))
              })
              use compressor <- result.try(
                fluid_ids.finalize(compressor, range)
                |> result.map_error(fn(error) {
                  ContainerOperationFailed(fluid_container.MalformedMessage(
                    "idAllocation",
                    string.inspect(error),
                  ))
                }),
              )
              Ok(#(Core(..core, compressor: Some(compressor)), [], []))
            }
            fluid_container.RuntimeSchemaChange(_) ->
              case core.persistence {
                Some(_) -> Ok(#(core, [], []))
                None ->
                  Error(BadBootstrapSeed(
                    "runtime schema changes require persisted document metadata",
                  ))
              }
          },
        )
        let ordinals = case message.kind {
          fluid_container.ChannelOperation(route, _) -> {
            use address <- result.try(
              fluid_container.route_key(route)
              |> result.map_error(ContainerOperationFailed),
            )
            case dict.get(core.channels, address) {
              Ok(channel.TreeState(_)) -> {
                let prior = dict.get(ordinals, address) |> result.unwrap(0)
                Ok(dict.insert(ordinals, address, prior + 1))
              }
              _ -> Ok(ordinals)
            }
          }
          _ -> Ok(ordinals)
        }
        use ordinals <- result.try(ordinals)
        let runtime_events = case message.kind, own {
          fluid_container.DatastoreAlias(datastore, alias), True ->
            list.append(runtime_events, [
              AliasSettled(
                datastore,
                alias,
                case alias_available(before, datastore, alias) {
                  True -> container.AliasSuccess
                  False -> container.AliasConflict
                },
              ),
            ])
          _, _ -> runtime_events
        }
        Ok(#(
          core,
          list.append(
            events,
            list.filter(more_events, fn(event) {
              case event.1 {
                channel.TreeEvent(_) -> !list.contains(events, event)
                _ -> True
              }
            }),
          ),
          list.append(resolutions, more_resolutions),
          ordinals,
          runtime_events,
        ))
      },
    ),
  )
  use candidate <- result.try(case own, candidate.in_flight {
    True, [InFlightBatch(..), ..rest] -> Ok(Core(..candidate, in_flight: rest))
    True, _ -> Error(AckMismatch("own outer submission was not pending"))
    False, _ -> Ok(candidate)
  })
  Ok(#(candidate, events, resolutions, runtime_events))
}

fn alias_available(core: Core, datastore: String, alias: String) -> Bool {
  dict.has_key(core.routing.datastores, datastore)
  && !dict.has_key(core.routing.datastores, alias)
  && !dict.has_key(core.routing.aliases, alias)
}

fn recover_resubmission(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
  batch: fluid_container.DecodedBatch,
  batch_id: Option(String),
) -> Result(Core, CoreError) {
  case core.recovery_replay, core.in_flight, msg.client_id {
    Some(_),
      [InFlightBatch(client_id: original, ..) as first, ..rest],
      Some(client)
      if client != core.client_id && client != original
    -> {
      case
        batch_id == Some(resubmitted_batch_id(first))
        && in_flight_has_tree_items(core, first)
      {
        False -> Ok(core)
        True -> {
          use candidate <- result.try(recovery_submission_candidate(
            core,
            msg,
            batch,
            first,
          ))
          case candidate {
            None -> Ok(core)
            Some(first) -> {
              let assert InFlightBatch(..) = first
              Ok(
                Core(
                  ..core,
                  in_flight: [
                    InFlightBatch(
                      ..first,
                      client_id: client,
                      client_sequence_number: msg.client_sequence_number,
                      reference_sequence_number: msg.reference_sequence_number,
                      batch_id: batch_id,
                    ),
                    ..rest
                  ],
                  reconnect_barrier: case core.reconnect_barrier {
                    None -> None
                    Some(barrier) ->
                      Some(
                        ReconnectBarrier(
                          ..barrier,
                          previous_clients: list.unique([
                            client,
                            ..barrier.previous_clients
                          ]),
                        ),
                      )
                  },
                ),
              )
            }
          }
        }
      }
    }
    _, _, _ -> Ok(core)
  }
}

fn recovery_submission_candidate(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
  batch: fluid_container.DecodedBatch,
  first: InFlight,
) -> Result(Option(InFlight), CoreError) {
  let assert InFlightBatch(items: items, grouped: grouped, ..) = first
  let actual = list.map(batch.messages, fn(item) { item.kind })
  use same <- result.try(same_batch_items(core, actual, items))
  case same && grouped == batch.grouped {
    True -> Ok(Some(first))
    False -> {
      use authoring <- result.try(case core.recovery_replay {
        Some(RecoveryReplay(_, authoring_points)) ->
          dict.get(authoring_points, msg.reference_sequence_number)
          |> result.map_error(fn(_) {
            HistoryGap("recovery submission authoring point is not retained")
          })
        None -> Error(AckMismatch("recovery has no sequenced replay"))
      })
      use #(rebuilt, _) <- result.try(resubmit(
        Core(
          ..authoring,
          next_client_sequence_number: msg.client_sequence_number,
        ),
      ))
      case
        list.find(rebuilt.in_flight, fn(candidate) {
          resubmitted_batch_id(candidate) == resubmitted_batch_id(first)
        })
      {
        Ok(
          InFlightBatch(items: rebuilt_items, grouped: rebuilt_grouped, ..) as candidate,
        ) -> {
          use same <- result.try(same_batch_items(core, actual, rebuilt_items))
          Ok(case same && rebuilt_grouped == batch.grouped {
            True -> Some(candidate)
            False -> None
          })
        }
        _ -> Error(AckMismatch("recovery lost its pending submission"))
      }
    }
  }
}

fn same_batch_items(
  core: Core,
  actual: List(fluid_container.MessageKind),
  expected: List(fluid_container.MessageKind),
) -> Result(Bool, CoreError) {
  case actual, expected {
    [], [] -> Ok(True)
    [fluid_container.ChannelOperation(route, received), ..rest],
      [fluid_container.ChannelOperation(expected_route, sent), ..expected_rest]
      if route == expected_route
    -> {
      use same <- result.try(case fluid_container.route_key(route) {
        Ok(address) ->
          case dict.get(core.channels, address), core.compressor {
            Ok(channel.TreeState(state)), Some(compressor) -> {
              case wire.json_semantically_equal(received, sent) {
                True -> Ok(True)
                False -> {
                  use #(a, received_message) <- result.try(
                    tree_runtime.decode_message(
                      json.to_string(received),
                      state,
                      compressor,
                    )
                    |> result.map_error(fn(error) {
                      TreeOperationFailed(address, error)
                    }),
                  )
                  use #(b, sent_message) <- result.try(
                    tree_runtime.decode_message(
                      json.to_string(sent),
                      state,
                      compressor,
                    )
                    |> result.map_error(fn(error) {
                      TreeOperationFailed(address, error)
                    }),
                  )
                  Ok(
                    a == b
                    && received_message.commit.custom_metadata
                    == sent_message.commit.custom_metadata,
                  )
                }
              }
            }
            Ok(state), _ -> {
              use _ <- result.try(case state {
                channel.JsonOtState(_) ->
                  list.try_map([received, sent], fn(contents) {
                    wire_op.parse_json_ot_operation(json.to_string(contents))
                    |> result.map_error(fn(error) {
                      case error {
                        json_ot.UnsupportedInstruction(name) ->
                          UnsupportedJsonOtSubmission(address, name)
                        _ -> AckMismatch("invalid JSON OT submission contents")
                      }
                    })
                  })
                  |> result.map(fn(_) { Nil })
                _ -> Ok(Nil)
              })
              use decoder <- result.try(
                wire_op.channel_operation_decoder(channel.channel_type(state))
                |> result.map_error(ChannelBoundaryFailed),
              )
              use received_operation <- result.try(
                json.parse(json.to_string(received), decoder)
                |> result.map_error(fn(_) {
                  AckMismatch("invalid echoed channel contents")
                }),
              )
              use sent_operation <- result.try(
                json.parse(json.to_string(sent), decoder)
                |> result.map_error(fn(_) {
                  AckMismatch("invalid pending channel contents")
                }),
              )
              Ok(
                channel.same_shape(received_operation, sent_operation)
                && wire.json_semantically_equal(received, sent),
              )
            }
            _, _ -> Ok(False)
          }
        Error(error) -> Error(ContainerOperationFailed(error))
      })
      use remaining <- result.try(same_batch_items(core, rest, expected_rest))
      Ok(same && remaining)
    }
    [fluid_container.ChannelAttach(route, type_name, snapshot), ..rest],
      [
        fluid_container.ChannelAttach(expected_route, expected_type, sent),
        ..expected_rest
      ]
    -> {
      use remaining <- result.try(same_batch_items(core, rest, expected_rest))
      Ok(
        route == expected_route
        && type_name == expected_type
        && wire.json_semantically_equal(snapshot, sent)
        && remaining,
      )
    }
    [fluid_container.DatastoreAttach(datastore, contents), ..rest],
      [
        fluid_container.DatastoreAttach(expected_datastore, sent),
        ..expected_rest
      ]
    -> {
      use remaining <- result.try(same_batch_items(core, rest, expected_rest))
      Ok(
        datastore == expected_datastore
        && wire.json_semantically_equal(contents, sent)
        && remaining,
      )
    }
    [first, ..rest], [second, ..expected_rest] -> {
      use remaining <- result.try(same_batch_items(core, rest, expected_rest))
      Ok(first == second && remaining)
    }
    _, _ -> Ok(False)
  }
}

fn handle_channel_operation(
  core: Core,
  msg: SequencedDocumentMessage(dynamic.Dynamic),
  container_index_in_batch: Int,
  operation: wire_op.OperationContents,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  case operation {
    wire_op.AttachOperation(address, snapshot) ->
      case is_own_operation(core, msg.client_id) {
        True ->
          with_pending_item(core, container_index_in_batch, fn(core) {
            ack_own_attach(
              core,
              msg.client_id,
              msg.client_sequence_number,
              address,
              snapshot,
            )
          })
        False -> remote_attach(core, msg.sequence_number, address, snapshot)
      }
    wire_op.ChannelOperation(address, raw_contents) ->
      // The operation envelope carries no channel type; the registry is the
      // authoritative source, so decode against the addressed channel's own
      // grammar. Channels are always attached before their operations arrive.
      case dict.get(core.channels, address) {
        Error(_) -> Error(UnknownChannel(address, msg.sequence_number))
        Ok(state) -> {
          use context <- result.try(handle_context(address))
          use bound <- result.try(
            handle.bind_serialized_references(
              wire.dynamic_to_json(raw_contents),
              context,
            )
            |> result.map_error(fn(error) {
              ContainerOperationFailed(fluid_container.InvalidRoute(
                "handle",
                string.inspect(error),
              ))
            }),
          )
          use decoder <- result.try(
            wire_op.channel_operation_decoder(channel.channel_type(state))
            |> result.map_error(ChannelBoundaryFailed),
          )
          let decoded = case state {
            channel.JsonOtState(_) ->
              wire_op.parse_json_ot_operation(json.to_string(bound))
              |> result.map(channel.JsonOtOperation)
              |> result.map_error(fn(error) {
                case error {
                  json_ot.UnsupportedInstruction(name) ->
                    UnsupportedJsonOtHistory(address, msg.sequence_number, name)
                  _ -> BadOperationContents(msg.sequence_number)
                }
              })
            _ ->
              json.parse(json.to_string(bound), decoder)
              |> result.replace_error(BadOperationContents(msg.sequence_number))
          }
          case decoded {
            Error(error) -> Error(error)
            Ok(operation) ->
              case is_own_operation(core, msg.client_id) {
                True ->
                  with_pending_item(core, container_index_in_batch, fn(core) {
                    ack_own_operation(
                      core,
                      msg.client_id,
                      msg.client_sequence_number,
                      address,
                      state,
                      operation,
                      msg.sequence_number,
                      msg.minimum_sequence_number,
                      msg.reference_sequence_number,
                      container_index_in_batch,
                    )
                  })
                False ->
                  apply_remote_channel(
                    core,
                    msg.client_id,
                    msg.sequence_number,
                    msg.minimum_sequence_number,
                    msg.reference_sequence_number,
                    container_index_in_batch,
                    address,
                    state,
                    operation,
                  )
              }
          }
        }
      }
  }
}

fn tree_commit_events(
  address: String,
  state: tree_kernel.TreeState,
  commit: history.Commit,
  own: Bool,
  pending_local: Bool,
) -> Result(List(#(String, ChannelEvent)), CoreError) {
  case own, pending_local {
    False, _ ->
      Ok([
        #(
          address,
          channel.TreeCommitApplied(
            commit.revision,
            tree_types.DefaultCommit,
            False,
            False,
          ),
        ),
      ])
    True, False -> Ok([])
    True, True -> {
      use pending <- result.try(
        tree_kernel.history_view(state).pending
        |> list.find(fn(entry) { entry.revision == commit.revision })
        |> result.map_error(fn(_) {
          TreeOperationFailed(
            address,
            tree_types.InvalidHistory(
              "local acknowledgement has no pending commit",
            ),
          )
        }),
      )
      Ok([
        #(
          address,
          channel.TreeCommitSettled(
            commit.revision,
            tree_runtime.commit_outcome(pending.change),
          ),
        ),
      ])
    }
  }
}

fn with_pending_item(
  core: Core,
  index: Int,
  apply: fn(Core) ->
    Result(
      #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
      CoreError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  case core.in_flight {
    [InFlightBatch(pending: pending, ..), ..] -> {
      use item <- result.try(
        list.drop(pending, index)
        |> list.first
        |> result.map_error(fn(_) {
          AckMismatch("pending batch item is missing")
        }),
      )
      use #(applied, events, resolutions) <- result.try(apply(
        Core(..core, in_flight: [item]),
      ))
      Ok(#(Core(..applied, in_flight: core.in_flight), events, resolutions))
    }
    _ -> Error(AckMismatch("own outer submission is not pending"))
  }
}

fn is_own_operation(core: Core, message_client_id: Option(String)) -> Bool {
  case message_client_id {
    None -> False
    Some(cid) ->
      cid == core.client_id
      || case core.in_flight {
        [head, ..] -> in_flight_client_id(head) == cid
        [] -> False
      }
  }
}

fn in_flight_client_id(entry: InFlight) -> String {
  case entry {
    InFlightBatch(client_id: client_id, ..) -> client_id
    InFlightOperation(client_id: client_id, ..) -> client_id
    InFlightAttach(client_id: client_id, ..) -> client_id
  }
}

fn remote_attach(
  core: Core,
  sequence_number: Int,
  address: String,
  snapshot: Snapshot,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  use _ <- result.try(seed_requirement(
    dict.has_key(core.routing.datastores, route.data_store_id),
    "channel datastore is not registered",
  ))
  case has_channel(core, address) {
    True -> Error(DuplicateAttach(address, sequence_number))
    False -> {
      use state <- result.try(case snapshot {
        channel.TreeSnapshot(snapshot) -> {
          use compressor <- result.try(
            core.compressor
            |> option.to_result(BadBootstrapSeed(
              "tree attach requires a document compressor",
            )),
          )
          use view_id <- result.try(attachment_view_id(core, route))
          tree_runtime.restore_unviewed(snapshot, view_id, compressor)
          |> result.map(channel.TreeState)
          |> result.map_error(fn(error) {
            BadSummaryChannel(address: address, detail: string.inspect(error))
          })
        }
        snapshot ->
          channel.from_snapshot(snapshot, replica: core.client_id)
          |> result.map_error(fn(detail) {
            BadSummaryChannel(address: address, detail: detail)
          })
      })
      use core <- result.try(
        add_attached_channel(core, address, state)
        |> sync_tree_checkouts,
      )
      Ok(#(core, [], []))
    }
  }
}

fn attachment_view_id(
  core: Core,
  route: fluid_container.Route,
) -> Result(fluid_ids.StableId, CoreError) {
  fluid_ids.stable_id(route.channel_id)
  |> result.lazy_or(fn() { fluid_ids.stable_id(core.client_id) })
  |> result.lazy_or(fn() {
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000001")
  })
  |> result.map_error(fn(error) {
    BadBootstrapSeed("tree attach view identity: " <> string.inspect(error))
  })
}

fn apply_remote_channel(
  core: Core,
  message_client_id: Option(String),
  sequence_number: Int,
  minimum_sequence_number: Int,
  reference_sequence_number: Int,
  container_index_in_batch: Int,
  address: String,
  state: ChannelState,
  operation: channel.ChannelOperation,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  let meta =
    SequencedMeta(
      sequence_number: sequence_number,
      last_seen_sequence_number: core.last_seen_sequence_number,
      minimum_sequence_number: minimum_sequence_number,
      author: option.map(message_client_id, client_id_to_int)
        |> option.unwrap(0),
      self: client_id_to_int(core.client_id),
      quorum: quorum_of(core, message_client_id),
      roster: set.to_list(core.members),
      reference_sequence_number: reference_sequence_number,
      container_index_in_batch: container_index_in_batch,
      transport_author: message_client_id,
    )
  case channel.apply_remote(state, operation, meta) {
    Ok(#(state, events, owed)) ->
      Ok(
        #(
          enqueue_owed(
            put_attached_channel(core, address, state),
            address,
            owed,
          ),
          tag_events(address, events),
          [],
        ),
      )
    Error(channel.OrMapOperationFailed(detail)) ->
      Error(OrMapOperationFailed(address, detail))
    Error(channel.UnexpectedAck(detail))
    | Error(channel.WrongChannelType(detail))
    | Error(channel.CorruptRemoteOperation(detail))
    | Error(channel.UnsupportedP2p(detail)) -> Error(AckMismatch(detail))
    Error(error) -> Error(ChannelBoundaryFailed(error))
  }
}

/// Add the owed follow-up operations that a kernel released while it applied a
/// sequenced operation, keyed by channel address. `collect_released_operations`
/// then stamps them and submits them after the current batch. This function is
/// public, so that a test can fill the buffer without a kernel that produces
/// operations.
pub fn enqueue_owed(
  core: Core,
  address: String,
  owed: List(channel.ChannelOperation),
) -> Core {
  case owed {
    [] -> core
    _ -> {
      let existing = dict.get(core.owed, address) |> result.unwrap([])
      Core(
        ..core,
        owed: dict.insert(core.owed, address, list.append(existing, owed)),
      )
    }
  }
}

fn ack_own_attach(
  core: Core,
  message_client_id: Option(String),
  client_sequence_number: Int,
  address: String,
  echoed: Snapshot,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  case core.in_flight {
    [] ->
      Error(AckMismatch(
        "own attach sequenced with csn "
        <> int.to_string(client_sequence_number)
        <> " but in-flight queue is empty",
      ))
    [head, ..rest] ->
      case head {
        InFlightBatch(..) -> Error(AckMismatch("expected grouped batch ack"))
        InFlightAttach(
          client_id: client_id,
          client_sequence_number: head_client_sequence_number,
          address: head_address,
          snapshot: snapshot,
        ) ->
          case
            Some(client_id) == message_client_id
            && head_client_sequence_number == client_sequence_number
            && head_address == address
            && channel.same_snapshot(snapshot, echoed)
          {
            True -> Ok(#(Core(..core, in_flight: rest), [], []))
            False ->
              Error(AckMismatch(
                "expected attach ack for csn "
                <> int.to_string(head_client_sequence_number)
                <> ", got csn "
                <> int.to_string(client_sequence_number),
              ))
          }
        InFlightOperation(
          client_sequence_number: head_client_sequence_number,
          ..,
        ) ->
          Error(AckMismatch(
            "expected channel op ack for csn "
            <> int.to_string(head_client_sequence_number)
            <> ", got attach ack for csn "
            <> int.to_string(client_sequence_number),
          ))
      }
  }
}

fn ack_own_operation(
  core: Core,
  message_client_id: Option(String),
  client_sequence_number: Int,
  address: String,
  state: ChannelState,
  echoed: channel.ChannelOperation,
  sequence_number: Int,
  minimum_sequence_number: Int,
  reference_sequence_number: Int,
  container_index_in_batch: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(#(String, Resolution))),
  CoreError,
) {
  case core.in_flight {
    [] ->
      Error(AckMismatch(
        "own op sequenced with csn "
        <> int.to_string(client_sequence_number)
        <> " but in-flight queue is empty",
      ))
    [head, ..rest] ->
      case head {
        InFlightBatch(..) -> Error(AckMismatch("expected grouped batch ack"))
        InFlightOperation(
          client_id: client_id,
          client_sequence_number: head_client_sequence_number,
          address: head_address,
          operation: operation,
          meta: meta,
        ) ->
          case
            Some(client_id) == message_client_id
            && head_client_sequence_number == client_sequence_number
            && head_address == address
            && channel.same_shape(operation, echoed)
          {
            False ->
              Error(AckMismatch(
                "expected ack for csn "
                <> int.to_string(head_client_sequence_number)
                <> ", got csn "
                <> int.to_string(client_sequence_number),
              ))
            True -> {
              let sequenced_meta =
                SequencedMeta(
                  sequence_number: sequence_number,
                  last_seen_sequence_number: core.last_seen_sequence_number,
                  minimum_sequence_number: minimum_sequence_number,
                  author: client_id_to_int(core.client_id),
                  self: client_id_to_int(core.client_id),
                  quorum: quorum_of(core, Some(core.client_id)),
                  roster: set.to_list(core.members),
                  reference_sequence_number: reference_sequence_number,
                  container_index_in_batch: container_index_in_batch,
                  transport_author: message_client_id,
                )
              case channel.applies_own_on_sequence(state) {
                // Consensus kernels (PactMap) take effect only on sequencing,
                // regardless of author. Reclaim the in-flight entry here, then
                // apply the operation through the same `apply_remote` path a
                // remote client would, capturing any owed follow-up (e.g. an
                // Accept).
                True ->
                  case channel.apply_remote(state, operation, sequenced_meta) {
                    Ok(#(state, events, owed)) ->
                      Ok(
                        #(
                          enqueue_owed(
                            Core(
                              ..core,
                              channels: dict.insert(
                                core.channels,
                                address,
                                state,
                              ),
                              in_flight: rest,
                            ),
                            address,
                            owed,
                          ),
                          tag_events(address, events),
                          [],
                        ),
                      )
                    Error(channel.OrMapOperationFailed(detail)) ->
                      Error(OrMapOperationFailed(address, detail))
                    Error(channel.UnexpectedAck(detail))
                    | Error(channel.WrongChannelType(detail))
                    | Error(channel.CorruptRemoteOperation(detail))
                    | Error(channel.UnsupportedP2p(detail)) ->
                      Error(AckMismatch(detail))
                    Error(error) -> Error(ChannelBoundaryFailed(error))
                  }
                False ->
                  case
                    channel.ack_local(state, operation, meta, sequenced_meta)
                  {
                    Ok(#(state, events, resolution)) ->
                      Ok(#(
                        Core(
                          ..core,
                          channels: dict.insert(core.channels, address, state),
                          in_flight: rest,
                        ),
                        tag_events(address, events),
                        tag_resolution(address, resolution),
                      ))
                    Error(channel.OrMapOperationFailed(detail)) ->
                      Error(OrMapOperationFailed(address, detail))
                    Error(channel.UnexpectedAck(detail))
                    | Error(channel.WrongChannelType(detail))
                    | Error(channel.CorruptRemoteOperation(detail))
                    | Error(channel.UnsupportedP2p(detail)) ->
                      Error(AckMismatch(detail))
                    Error(error) -> Error(ChannelBoundaryFailed(error))
                  }
              }
            }
          }
        InFlightAttach(client_sequence_number: head_client_sequence_number, ..) ->
          Error(AckMismatch(
            "expected attach ack for csn "
            <> int.to_string(head_client_sequence_number)
            <> ", got channel op ack for csn "
            <> int.to_string(client_sequence_number),
          ))
      }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Outbound
// ─────────────────────────────────────────────────────────────────────────────

pub fn create_detached_data_store(
  core: Core,
  id: String,
) -> Result(Core, CoreError) {
  use _ <- result.try(
    fluid_container.route_key(fluid_container.Route(id, "root"))
    |> result.map_error(ContainerOperationFailed),
  )
  use _ <- result.try(seed_requirement(
    !dict.has_key(core.routing.datastores, id)
      && !dict.has_key(core.routing.aliases, id)
      && !dict.has_key(core.local_datastores, id),
    "duplicate datastore identity",
  ))
  use compressor <- result.try(case core.compressor {
    Some(compressor) -> Ok(compressor)
    None ->
      Error(BadBootstrapSeed(
        "declared datastore creation requires a document compressor",
      ))
  })
  use #(compressor, _) <- result.try(
    fluid_ids.generate(compressor)
    |> result.map_error(fn(error) { BadBootstrapSeed(string.inspect(error)) }),
  )
  let core =
    Core(
      ..core,
      compressor: Some(compressor),
      local_datastores: dict.insert(
        core.local_datastores,
        id,
        LocalDatastore([graph_datastore_type], "root"),
      ),
    )
  create_detached(core, id <> "/root", channel.InitMap)
}

pub fn try_set_alias(
  core: Core,
  data_store_id: String,
  alias: String,
) -> Result(
  #(Core, List(wire.OutboundOperation), Option(container.AliasResult)),
  CoreError,
) {
  use _ <- result.try(seed_requirement(
    !string.is_empty(alias) && !string.contains(alias, "/"),
    "datastore alias must be nonempty and contain no slash",
  ))
  use _ <- result.try(
    fluid_container.route_key(fluid_container.Route(alias, "root"))
    |> result.map_error(ContainerOperationFailed),
  )
  use _ <- result.try(seed_requirement(
    dict.has_key(core.routing.datastores, data_store_id)
      || dict.has_key(core.local_datastores, data_store_id),
    "unknown datastore alias target",
  ))
  case dict.get(core.alias_claims, data_store_id) {
    Ok(existing) if existing != alias ->
      Ok(#(core, [], Some(container.AlreadyAliased)))
    Ok(_) -> {
      let pending =
        list.any(core.in_flight, fn(entry) {
          case entry {
            InFlightBatch(items: items, ..) ->
              list.contains(
                items,
                fluid_container.DatastoreAlias(data_store_id, alias),
              )
            _ -> False
          }
        })
      Ok(
        #(core, [], case pending {
          True -> None
          False -> Some(container.AliasSuccess)
        }),
      )
    }
    Error(_) -> {
      use <- bool.guard(
        list.any(dict.to_list(core.alias_claims), fn(claim) {
          claim.1 == alias
          && list.any(core.in_flight, fn(entry) {
            case entry {
              InFlightBatch(items: items, ..) ->
                list.contains(
                  items,
                  fluid_container.DatastoreAlias(claim.0, alias),
                )
              _ -> False
            }
          })
        }),
        Ok(#(core, [], Some(container.AliasConflict))),
      )
      use reference <- result.try(
        handle.reference_from_path("/" <> data_store_id <> "/root")
        |> result.map_error(fn(error) {
          BadBootstrapSeed(string.inspect(error))
        }),
      )
      use #(core, prepared) <- result.try(
        prepare_graph_attachments(core, [reference]),
      )
      let kinds =
        list.append(prepared, [
          fluid_container.DatastoreAlias(data_store_id, alias),
        ])
      let count = list.length(kinds)
      let grouped = count > 1
      let csn = core.next_client_sequence_number
      let batch_id = case kinds {
        [fluid_container.IdAllocation(_), ..] ->
          Some(core.client_id <> "_[" <> int.to_string(csn) <> "]")
        _ -> None
      }
      let metadata = case grouped {
        True ->
          Some(
            json.object(
              list.append(
                case batch_id {
                  Some(id) -> [#("batchId", json.string(id))]
                  None -> []
                },
                [#("groupedOpCount", json.int(count))],
              ),
            ),
          )
        False -> None
      }
      use contents <- result.try(
        fluid_container.encode_batch(fluid_container.DecodedBatch(
          grouped,
          metadata,
          list.index_map(kinds, fn(kind, index) {
            let metadata = case grouped, index {
              True, 0 ->
                Some(
                  json.object(
                    list.append([#("batch", json.bool(True))], case batch_id {
                      Some(id) -> [#("batchId", json.string(id))]
                      None -> []
                    }),
                  ),
                )
              True, index if index == count - 1 ->
                Some(json.object([#("batch", json.bool(False))]))
              _, _ -> None
            }
            fluid_container.ContainerMessage(kind, index, metadata)
          }),
        ))
        |> result.map_error(ContainerOperationFailed),
      )
      use pending <- result.try(
        list.try_map(kinds, pending_tree_batch_item(core, csn, _)),
      )
      let outbound =
        wire.OutboundOperation(
          csn,
          core.last_seen_sequence_number,
          "op",
          contents,
          metadata,
        )
      Ok(#(
        Core(
          ..core,
          prepared_attachments: [],
          alias_claims: dict.insert(core.alias_claims, data_store_id, alias),
          next_client_sequence_number: csn + 1,
          in_flight: list.append(core.in_flight, [
            InFlightBatch(
              core.client_id,
              csn,
              core.last_seen_sequence_number,
              grouped,
              batch_id,
              kinds,
              pending,
            ),
          ]),
        ),
        [outbound],
        None,
      ))
    }
  }
}

fn has_pending_alias(core: Core) -> Bool {
  list.any(core.in_flight, fn(entry) {
    case entry {
      InFlightBatch(items: items, ..) ->
        list.any(items, fn(item) {
          case item {
            fluid_container.DatastoreAlias(_, _) -> True
            _ -> False
          }
        })
      _ -> False
    }
  })
}

pub fn create_detached(
  core: Core,
  address: String,
  init: channel.ChannelInit,
) -> Result(Core, CoreError) {
  use _ <- result.try(case channel.init_type(init) {
    channel.TreeChannel ->
      Error(
        ChannelBoundaryFailed(channel.UnsupportedTreeOperation(
          "native tree creation is not supported",
        )),
      )
    _ -> Ok(Nil)
  })
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  use canonical <- result.try(
    fluid_container.route_key(route)
    |> result.map_error(ContainerOperationFailed),
  )
  use _ <- result.try(seed_requirement(
    canonical == address
      && {
      dict.has_key(core.routing.datastores, route.data_store_id)
      || dict.has_key(core.local_datastores, route.data_store_id)
    },
    "detached channel has an invalid route",
  ))
  case address == root_address || has_channel(core, address) {
    True -> Ok(core)
    False ->
      Ok(
        Core(
          ..core,
          routing: register_channel_attributes(
            core.routing,
            address,
            channel.init_type(init),
          ),
          detached: dict.insert(
            core.detached,
            address,
            channel.new(init, replica: core.client_id),
          ),
        ),
      )
  }
}

@internal
pub fn create_live_tree(
  core: Core,
  store: Option(String),
  channel_id: String,
  stored: tree_schema.StoredSchema,
  initial: Option(tree_types.TreeValue),
  view: tree_schema.ViewSchema,
) -> Result(
  #(Core, String, tree_live.ViewToken, List(#(String, ChannelEvent))),
  tree_error.Error,
) {
  use _ <- result.try(
    tree_schema.can_view(stored, view)
    |> result.map_error(fn(_) { tree_error.IncompatibleView }),
  )
  use _ <- result.try(
    tree_schema.validate_root_construction(stored, initial)
    |> result.map_error(tree_error.InvalidValue),
  )
  use address <- result.try(
    case store {
      None -> new_channel_address(core, channel_id)
      Some(store) -> new_channel_address_in(core, store, channel_id)
    }
    |> result.map_error(live_core_error),
  )
  use compressor <- result.try(
    core.compressor
    |> option.to_result(tree_error.RuntimeFailure(
      "Tree creation requires a document compressor",
    )),
  )
  use #(compressor, generated) <- result.try(
    fluid_ids.generate(compressor)
    |> result.map_error(fn(error) {
      tree_error.RuntimeFailure(string.inspect(error))
    }),
  )
  use revision <- result.try(
    fluid_ids.decompress(compressor, generated)
    |> result.map_error(fn(error) {
      tree_error.RuntimeFailure(string.inspect(error))
    }),
  )
  use #(core, events) <- result.try(
    create_detached_tree_with_events(
      Core(..core, compressor: Some(compressor)),
      address,
      stored,
      initial,
      revision,
    )
    |> result.map_error(live_core_error),
  )
  use #(core, address, token) <- result.try(open_live_tree(
    core,
    Some(handle.encode_handle(address)),
    view,
    False,
  ))
  Ok(#(core, address, token, events))
}

pub fn create_detached_tree(
  core: Core,
  address: String,
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view_id: fluid_ids.StableId,
) -> Result(Core, CoreError) {
  create_detached_tree_with_events(core, address, stored, initial_root, view_id)
  |> result.map(fn(created) { created.0 })
}

pub fn create_detached_tree_with_events(
  core: Core,
  address: String,
  stored: tree_schema.StoredSchema,
  initial_root: Option(tree_types.TreeValue),
  view_id: fluid_ids.StableId,
) -> Result(#(Core, List(#(String, ChannelEvent))), CoreError) {
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  use canonical <- result.try(
    fluid_container.route_key(route)
    |> result.map_error(ContainerOperationFailed),
  )
  use _ <- result.try(seed_requirement(
    canonical == address
      && {
      dict.has_key(core.routing.datastores, route.data_store_id)
      || dict.has_key(core.local_datastores, route.data_store_id)
    },
    "detached tree has an invalid route",
  ))
  use _ <- result.try(seed_requirement(
    address != root_address && !has_channel(core, address),
    "duplicate channel identity",
  ))
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree creation requires a document compressor",
    )),
  )
  use #(state, compressor, commit) <- result.try(
    tree_runtime.create_detached_with_commit(
      stored,
      initial_root,
      view_id,
      compressor,
      core.last_seen_sequence_number,
      core.minimum_sequence_number,
    )
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  let forest =
    tree_branch.new(
      tree_branch.origin(core.client_id, "document", address),
      state,
    )
  let core =
    Core(
      ..core,
      compressor: Some(compressor),
      routing: register_channel_attributes(
        core.routing,
        address,
        channel.TreeChannel,
      ),
      detached: dict.insert(core.detached, address, channel.TreeState(state)),
      tree_checkouts: dict.insert(core.tree_checkouts, address, forest),
    )
  Ok(#(
    core,
    list.append(
      [
        #(
          address,
          channel.TreeCommitApplied(
            commit.revision,
            tree_types.DefaultCommit,
            True,
            False,
          ),
        ),
        #(address, channel.TreeEvent(tree_kernel.SchemaChanged(True))),
      ],
      list.append(
        case initial_root {
          None -> []
          Some(_) -> [
            #(address, channel.TreeEvent(tree_kernel.TreeChanged(True))),
          ]
        },
        [
          #(
            address,
            channel.TreeCommitSettled(commit.revision, tree_types.FullyApplied),
          ),
        ],
      ),
    ),
  ))
}

pub fn has_channel(core: Core, address: String) -> Bool {
  dict.has_key(core.channels, address) || dict.has_key(core.detached, address)
}

pub fn has_tree(core: Core) -> Bool {
  core.channels
  |> dict.values
  |> list.any(fn(state) {
    case state {
      channel.TreeState(_) -> True
      _ -> False
    }
  })
}

pub fn has_pending_tree(core: Core) -> Bool {
  list.any(core.in_flight, fn(entry) {
    case entry {
      InFlightBatch(items: items, ..) ->
        list.any(items, fn(item) {
          case item {
            fluid_container.ChannelOperation(route, _) ->
              case fluid_container.route_key(route) {
                Ok(address) ->
                  case dict.get(core.channels, address) {
                    Ok(channel.TreeState(_)) -> True
                    _ -> False
                  }
                Error(_) -> False
              }
            _ -> False
          }
        })
      _ -> False
    }
  })
}

fn sync_tree_checkouts(core: Core) -> Result(Core, CoreError) {
  let addresses =
    list.unique(list.append(core.channel_order, dict.keys(core.detached)))
  use checkouts <- result.try(
    list.try_fold(addresses, core.tree_checkouts, fn(checkouts, address) {
      case find_channel(core, address) {
        Ok(channel.TreeState(document)) -> {
          use forest <- result.try(case dict.get(checkouts, address) {
            Ok(forest) ->
              tree_branch.update_document(forest, fn(_) { Ok(#(document, Nil)) })
              |> result.map(fn(updated) { updated.0 })
              |> result.map_error(fn(error) {
                TreeOperationFailed(address, error)
              })
            Error(_) ->
              Ok(tree_branch.new(
                tree_branch.origin(core.client_id, "document", address),
                document,
              ))
          })
          Ok(dict.insert(checkouts, address, forest))
        }
        _ -> Ok(checkouts)
      }
    }),
  )
  Ok(
    Core(..core, tree_checkouts: checkouts)
    |> prune_tree_scopes,
  )
}

fn checkout_forest(
  core: Core,
  address: String,
) -> Result(tree_branch.Forest, CoreError) {
  use _ <- result.try(tree_channel(core, address))
  dict.get(core.tree_checkouts, address)
  |> result.map_error(fn(_) {
    TreeOperationFailed(
      address,
      tree_types.InvalidHistory("tree checkout registry is missing"),
    )
  })
}

fn resolve_tree_checkout(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(#(tree_branch.Forest, tree_branch.Checkout), CoreError) {
  use forest <- result.try(checkout_forest(core, address))
  use checkout <- result.try(
    tree_branch.checkout(forest, selector)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  Ok(#(forest, checkout))
}

fn selected_tree_state(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(tree_kernel.TreeState, CoreError) {
  case core.active_tree_transaction {
    Some(#(active_address, active_selector, _, transaction))
      if active_address == address && active_selector == selector
    -> Ok(tree_branch.transaction_state(transaction))
    _ -> {
      use #(forest, checkout) <- result.try(resolve_tree_checkout(
        core,
        address,
        selector,
      ))
      tree_branch.checkout_state(forest, checkout)
      |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
    }
  }
}

fn install_checkout_forest(
  core: Core,
  address: String,
  forest: tree_branch.Forest,
  compressor: fluid_ids.Compressor,
) -> Result(Core, CoreError) {
  use core <- result.try(install_checkout_forest_state(core, address, forest))
  Ok(Core(..core, compressor: Some(compressor)))
}

fn install_checkout_forest_state(
  core: Core,
  address: String,
  forest: tree_branch.Forest,
) -> Result(Core, CoreError) {
  use document <- result.try(
    tree_branch.checkout_state(forest, tree_branch.document(forest))
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use <- bool.guard(
    dict.get(core.tree_checkouts, address) == Ok(forest)
      && tree_channel(core, address) == Ok(document),
    Ok(core),
  )
  Ok(
    case dict.has_key(core.detached, address) {
      True ->
        Core(
          ..core,
          detached: dict.insert(
            core.detached,
            address,
            channel.TreeState(document),
          ),
          tree_checkouts: dict.insert(core.tree_checkouts, address, forest),
        )
      False ->
        Core(
          ..core,
          channels: dict.insert(
            core.channels,
            address,
            channel.TreeState(document),
          ),
          tree_checkouts: dict.insert(core.tree_checkouts, address, forest),
        )
    }
    |> prune_tree_scopes,
  )
}

pub fn fork_tree(
  core: Core,
  address: String,
  source_selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(#(Core, tree_types.LocalCheckoutId), CoreError) {
  use #(forest, source) <- result.try(resolve_tree_checkout(
    core,
    address,
    source_selector,
  ))
  use source_state <- result.try(
    tree_branch.checkout_state(forest, source)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use _ <- result.try(
    tree_schema.can_view(tree_kernel.stored_schema(source_state), view)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use #(forest, checkout) <- result.try(
    tree_branch.fork(forest, source)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  let assert tree_types.LocalCheckout(id) =
    tree_branch.checkout_selector(checkout)
  use core <- result.try(install_checkout_forest_state(core, address, forest))
  Ok(#(core, id))
}

pub fn tree_branch_status(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> TreeBranchStatus {
  case dict.get(core.tree_checkouts, address) {
    Ok(forest) ->
      case tree_branch.status(forest, selector) {
        tree_branch.DocumentBranch -> DocumentBranch
        tree_branch.BranchValid -> BranchValid
        tree_branch.BranchDisposed -> BranchDisposed
      }
    Error(_) -> BranchDisposed
  }
}

pub fn dispose_tree_branch(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Core, CoreError) {
  use _ <- result.try(case core.active_tree_transaction {
    Some(#(active_address, active_selector, _, _))
      if active_address == address && active_selector == selector
    -> transaction_error(address, "checkout has an active transaction")
    _ -> Ok(Nil)
  })
  use forest <- result.try(checkout_forest(core, address))
  use forest <- result.try(
    tree_branch.dispose_selector(forest, selector)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(install_checkout_forest_state(core, address, forest))
  Ok(
    remove_tree_publication_scope(core, address, selector)
    |> prune_tree_scopes,
  )
}

pub fn scope_tree_events(
  core: Core,
  events: List(#(String, ChannelEvent)),
) -> List(ScopedTreeEvent) {
  list.flat_map(events, fn(event) {
    let scopes = case event.1 {
      channel.TreeCommitSettled(revision, _) ->
        dict.get(core.tree_publication_scopes, event.0)
        |> result.unwrap([])
        |> list.find_map(fn(entry) {
          case entry.0 == revision {
            True -> Ok(entry.1)
            False -> Error(Nil)
          }
        })
        |> result.unwrap([tree_types.DocumentCheckout])
        |> list.filter(fn(selector) {
          tree_branch_status(core, event.0, selector) != BranchDisposed
        })
      _ -> [tree_types.DocumentCheckout]
    }
    list.map(scopes, fn(selector) { #(event.0, selector, event.1) })
  })
}

type LiveContext {
  LiveContext(
    address: String,
    selector: tree_types.CheckoutSelector,
    origin: tree_branch.Origin,
    state: tree_kernel.TreeState,
    handle_view: tree_schema.ViewSchema,
  )
}

type LiveResult =
  Result(
    #(
      Core,
      tree_live.Response,
      List(ScopedTreeEvent),
      List(wire.OutboundOperation),
    ),
    tree_error.Error,
  )

/// Resolve references and submit edits in the same core transition.
pub fn live_request(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  handle_view: tree_schema.ViewSchema,
  request: tree_live.Request,
) -> Result(
  #(
    Core,
    tree_live.Response,
    List(ScopedTreeEvent),
    List(wire.OutboundOperation),
  ),
  tree_error.Error,
) {
  use forest <- result.try(
    checkout_forest(core, address) |> result.map_error(live_core_error),
  )
  case request {
    tree_live.Close(token) -> live_close(core, address, selector, forest, token)
    tree_live.BranchStatus(token) -> {
      use _ <- result.try(
        case
          tree_live.view_matches(
            token,
            live_origin(core, address, forest),
            selector,
          )
        {
          True -> Ok(Nil)
          False -> Error(tree_error.ForeignOrigin)
        },
      )
      live_response(
        core,
        tree_live.BranchState(case tree_branch.status(forest, selector) {
          tree_branch.DocumentBranch -> tree_types.DocumentBranch
          tree_branch.BranchValid -> tree_types.BranchValid
          tree_branch.BranchDisposed -> tree_types.BranchDisposed
        }),
      )
    }
    _ -> live_request_on(core, address, selector, handle_view, request, forest)
  }
}

fn live_close(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  forest: tree_branch.Forest,
  token: tree_live.ViewToken,
) -> LiveResult {
  use _ <- result.try(
    case
      tree_live.view_matches(
        token,
        live_origin(core, address, forest),
        selector,
      )
    {
      True -> Ok(Nil)
      False -> Error(tree_error.ForeignOrigin)
    },
  )
  case selector {
    tree_types.DocumentCheckout ->
      live_response(live_close_scope(core, token), tree_live.Done)
    tree_types.LocalCheckout(_) -> {
      use core <- result.try(case tree_branch.status(forest, selector) {
        tree_branch.BranchDisposed -> Ok(core)
        _ ->
          dispose_tree_branch(core, address, selector)
          |> result.map_error(live_core_error)
      })
      live_response(prune_tree_scopes(core), tree_live.Done)
    }
  }
}

fn live_close_scope(core: Core, token: tree_live.ViewToken) -> Core {
  Core(
    ..core,
    live_anchors: live_anchor.close(core.live_anchors, token),
    live_views: dict.delete(core.live_views, token),
  )
}

fn live_request_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  handle_view: tree_schema.ViewSchema,
  request: tree_live.Request,
  forest: tree_branch.Forest,
) -> LiveResult {
  use _ <- result.try(case tree_branch.status(forest, selector) {
    tree_branch.BranchDisposed -> Error(tree_error.DisposedCheckout)
    _ -> Ok(Nil)
  })
  use state <- result.try(
    selected_tree_state(core, address, selector)
    |> result.map_error(live_core_error),
  )
  let context =
    LiveContext(
      address,
      selector,
      live_origin(core, address, forest),
      state,
      handle_view,
    )
  use _ <- result.try(case core.active_tree_transaction, request {
    _, tree_live.Close(_) -> Ok(Nil)
    Some(#(active_address, active_selector, active_view, _)), _
      if active_address == address
      && active_selector == selector
      && active_view != handle_view
    -> Error(tree_error.IncompatibleView)
    _, _ -> Ok(Nil)
  })
  case request {
    tree_live.RevertibleStatus(id) ->
      live_response(
        core,
        tree_live.RevertibleState(tree_revertible_is_valid_on(
          core,
          address,
          selector,
          id,
        )),
      )
    tree_live.DisposeRevertible(id) -> {
      use core <- result.try(
        case tree_revertible_is_valid_on(core, address, selector, id) {
          False -> Ok(core)
          True ->
            dispose_tree_revertible_on(core, address, selector, id)
            |> result.map_error(live_core_error)
        },
      )
      live_response(core, tree_live.Done)
    }
    tree_live.Revert(id, dispose) -> {
      use #(core, events, outbound) <- result.try(
        revert_tree_on(core, address, selector, id)
        |> result.map_error(live_core_error),
      )
      use core <- result.try(case dispose {
        False -> Ok(core)
        True ->
          dispose_tree_revertible_on(core, address, selector, id)
          |> result.map_error(live_core_error)
      })
      Ok(#(core, tree_live.Done, events, outbound))
    }
    tree_live.Bind(view) -> {
      use _ <- result.try(live_compatible(context, view))
      live_bind(core, context, view)
    }
    tree_live.Inspect(view) -> live_bind(core, context, view)
    tree_live.Compatibility(token) -> {
      use view <- result.try(live_view_schema(core, context, token))
      use compatibility <- result.try(
        tree_compatibility_on(core, address, selector, view)
        |> result.map_error(live_core_error),
      )
      live_response(core, tree_live.SchemaCompatibility(compatibility))
    }
    tree_live.Upgrade(token) -> {
      use view <- result.try(live_view_schema(core, context, token))
      use #(core, events, outbound) <- result.try(
        submit_tree_upgrade_on(core, address, selector, view)
        |> result.map_error(live_core_error),
      )
      Ok(#(core, tree_live.Done, events, outbound))
    }
    tree_live.Abort(token) -> {
      use _ <- result.try(live_view_schema(core, context, token))
      use #(core, events) <- result.try(
        abort_tree_transaction_on(core, address, selector)
        |> result.map_error(live_core_error),
      )
      Ok(#(core, tree_live.Done, events, []))
    }
    _ -> {
      use view <- result.try(live_request_view(request))
      use _ <- result.try(live_check_view(core, context, view))
      live_dispatch(core, context, request)
    }
  }
}

fn live_bind(
  core: Core,
  context: LiveContext,
  view: tree_schema.ViewSchema,
) -> LiveResult {
  let #(anchors, token) =
    live_anchor.open(core.live_anchors, context.origin, context.selector)
  live_response(
    Core(
      ..core,
      live_anchors: anchors,
      live_views: dict.insert(core.live_views, token, #(
        context.address,
        context.selector,
        view,
      )),
    ),
    tree_live.Bound(token),
  )
}

fn live_origin(
  core: Core,
  address: String,
  forest: tree_branch.Forest,
) -> tree_branch.Origin {
  case core.live_namespace {
    Some(namespace) -> tree_branch.origin(namespace, "document", address)
    None -> tree_branch.forest_origin(forest)
  }
}

@internal
pub fn live_core_error(error: CoreError) -> tree_error.Error {
  case error {
    TreeOperationFailed(_, error) -> tree_error.InvalidValue(error)
    WrongChannelType(_, expected, actual) ->
      tree_error.WrongChannel(string.inspect(expected), string.inspect(actual))
    UnknownChannel(address, _) ->
      tree_error.InvalidHandle("Unknown tree channel: " <> address)
    ContainerOperationFailed(_)
    | InboundFailed(_, _, _)
    | ChannelBoundaryFailed(_)
    | BadBootstrapSeed(_)
    | AckMismatch(_)
    | BadOperationContents(_)
    | UnsupportedJsonOtHistory(_, _, _)
    | UnsupportedJsonOtSubmission(_, _)
    | HistoryGap(_)
    | DuplicateAttach(_, _)
    | OrMapModeMismatch(_, _)
    | OrMapOperationFailed(_, _)
    | TaskNotAssigned(_, _)
    | DirectoryOperationFailed(_, _)
    | SequenceCrdtOperationFailed(_, _)
    | GCounterOperationFailed(_, _)
    | LwwRegisterOperationFailed(_, _)
    | LwwMapOperationFailed(_, _)
    | TextCrdtOperationFailed(_, _)
    | EmptyTreeEditBatch
    | BadSummaryChannel(_, _) ->
      tree_error.RuntimeFailure(string.inspect(error))
  }
}

fn live_owner(
  context: LiveContext,
  view: tree_live.ViewToken,
) -> Result(Nil, tree_error.Error) {
  case tree_live.view_matches(view, context.origin, context.selector) {
    True -> Ok(Nil)
    False -> Error(tree_error.ForeignOrigin)
  }
}

fn live_compatible(
  context: LiveContext,
  view: tree_schema.ViewSchema,
) -> Result(Nil, tree_error.Error) {
  use _ <- result.try(
    tree_schema.can_view(
      tree_kernel.stored_schema(context.state),
      context.handle_view,
    )
    |> result.map_error(fn(_) { tree_error.IncompatibleView }),
  )
  use _ <- result.try(
    tree_schema.can_view(tree_schema.view_to_stored(context.handle_view), view)
    |> result.map_error(fn(_) { tree_error.IncompatibleView }),
  )
  tree_schema.can_view(tree_kernel.stored_schema(context.state), view)
  |> result.map_error(fn(_) { tree_error.IncompatibleView })
}

fn live_check_view(
  core: Core,
  context: LiveContext,
  view: tree_live.ViewToken,
) -> Result(Nil, tree_error.Error) {
  use schema <- result.try(live_view_schema(core, context, view))
  live_compatible(context, schema)
}

fn live_view_schema(
  core: Core,
  context: LiveContext,
  view: tree_live.ViewToken,
) -> Result(tree_schema.ViewSchema, tree_error.Error) {
  use _ <- result.try(live_owner(context, view))
  use #(_, _, schema) <- result.try(
    dict.get(core.live_views, view)
    |> result.map_error(fn(_) { tree_error.ClosedTree }),
  )
  Ok(schema)
}

fn live_request_view(
  request: tree_live.Request,
) -> Result(tree_live.ViewToken, tree_error.Error) {
  case request {
    tree_live.RootRead(view)
    | tree_live.RootReplace(view, _)
    | tree_live.RootAcquire(view, _)
    | tree_live.Fork(view)
    | tree_live.Rebase(view, _)
    | tree_live.Merge(view, _, _)
    | tree_live.Compatibility(view)
    | tree_live.Upgrade(view)
    | tree_live.Begin(view, _)
    | tree_live.Commit(view)
    | tree_live.Abort(view)
    | tree_live.Close(view) -> Ok(view)
    tree_live.Read(anchor)
    | tree_live.Status(anchor)
    | tree_live.PropertyRead(anchor, _)
    | tree_live.PropertySet(anchor, _, _)
    | tree_live.ChildAcquire(anchor, _)
    | tree_live.ArrayRead(anchor, _)
    | tree_live.ArrayAcquire(anchor, _)
    | tree_live.ArrayInsert(anchor, _, _)
    | tree_live.ArrayRemove(anchor, _, _)
    | tree_live.ArrayMove(anchor, _, _, _, _)
    | tree_live.ArrayRemoveNode(anchor, _)
    | tree_live.ArrayMoveBefore(anchor, _, _, _)
    | tree_live.MapRead(anchor, _)
    | tree_live.MapAcquire(anchor, _)
    | tree_live.MapSet(anchor, _, _)
    | tree_live.MapDelete(anchor, _)
    | tree_live.Narrow(anchor, _) -> Ok(tree_live.anchor_view(anchor))
    tree_live.Bind(_)
    | tree_live.Inspect(_)
    | tree_live.BranchStatus(_)
    | tree_live.Revert(_, _)
    | tree_live.DisposeRevertible(_)
    | tree_live.RevertibleStatus(_) ->
      Error(tree_error.RuntimeFailure("Bind has no existing view"))
  }
}

fn live_response(core: Core, response: tree_live.Response) -> LiveResult {
  Ok(#(core, response, [], []))
}

fn live_snapshot(
  core: Core,
  value: Result(Option(tree_types.TreeValue), tree_types.TreeError),
) -> LiveResult {
  use value <- result.try(value |> result.map_error(tree_error.InvalidValue))
  live_response(core, tree_live.Snapshot(value))
}

fn live_edit(
  core: Core,
  context: LiveContext,
  edit: tree_types.Edit,
) -> LiveResult {
  use #(core, events, outbound) <- result.try(
    submit_tree_edits_on(core, context.address, context.selector, [edit])
    |> result.map_error(live_core_error),
  )
  Ok(#(core, tree_live.Done, events, outbound))
}

fn live_field_edit(
  path: tree_types.FieldPath,
  value: Option(tree_types.TreeValue),
) -> tree_types.Edit {
  case value {
    Some(value) -> tree_types.SetField(path, value)
    None -> tree_types.ClearField(path)
  }
}

fn live_reference(
  core: Core,
  context: LiveContext,
  anchor: tree_live.AnchorToken,
) -> Result(#(tree_types.FieldPath, tree_types.TreeValue), tree_error.Error) {
  use reference <- result.try(live_resolve(core, context, anchor))
  use path <- result.try(
    tree_kernel.path_of_reference(context.state, reference)
    |> result.map_error(tree_error.InvalidValue),
  )
  use value <- result.try(
    tree_kernel.read_reference(context.state, reference)
    |> result.map_error(tree_error.InvalidValue),
  )
  Ok(#(path, value))
}

fn live_resolve(
  core: Core,
  context: LiveContext,
  anchor: tree_live.AnchorToken,
) -> Result(forest.NodeRef, tree_error.Error) {
  use _ <- result.try(live_check_view(
    core,
    context,
    tree_live.anchor_view(anchor),
  ))
  live_anchor.resolve(
    core.live_anchors,
    context.origin,
    context.selector,
    anchor,
    tree_kernel.visible_forest(context.state),
  )
}

type LiveKind {
  CompositeKind
  ObjectKind
  ArrayKind
  MapKind
}

fn live_kind(
  value: tree_types.TreeValue,
  kind: LiveKind,
) -> Result(Nil, tree_error.Error) {
  case value, kind {
    tree_types.ObjectValue(_, _), ObjectKind
    | tree_types.ArrayValue(_, _), ArrayKind
    | tree_types.MapValue(_, _), MapKind
    | tree_types.ObjectValue(_, _), CompositeKind
    | tree_types.ArrayValue(_, _), CompositeKind
    | tree_types.MapValue(_, _), CompositeKind
    -> Ok(Nil)
    _, _ -> {
      let expected = case kind {
        CompositeKind -> "composite"
        ObjectKind -> "object"
        ArrayKind -> "array"
        MapKind -> "map"
      }
      Error(tree_error.WrongKind(expected, tree_schema.value_identifier(value)))
    }
  }
}

fn live_path(
  core: Core,
  context: LiveContext,
  anchor: tree_live.AnchorToken,
  kind: LiveKind,
) -> Result(tree_types.FieldPath, tree_error.Error) {
  use #(path, value) <- result.try(live_reference(core, context, anchor))
  use _ <- result.try(live_kind(value, kind))
  Ok(path)
}

fn live_property(
  core: Core,
  context: LiveContext,
  anchor: tree_live.AnchorToken,
  proof: tree_live.FieldProof,
) -> Result(tree_types.FieldPath, tree_error.Error) {
  use #(path, value) <- result.try(live_reference(core, context, anchor))
  use _ <- result.try(live_kind(value, ObjectKind))
  use actual <- result.try(
    tree_schema.field_schema(
      tree_kernel.stored_schema(context.state),
      tree_schema.value_identifier(value),
      proof.key,
    )
    |> result.map_error(fn(_) { tree_error.WrongProperty(proof.key) }),
  )
  case
    actual.cardinality == proof.definition.cardinality
    && list.sort(actual.allowed_types, string.compare)
    == list.sort(proof.definition.allowed_types, string.compare)
  {
    True -> Ok(list.append(path, [proof.key]))
    False -> Error(tree_error.WrongProperty(proof.key))
  }
}

fn live_acquire(
  core: Core,
  context: LiveContext,
  view: tree_live.ViewToken,
  path: tree_types.FieldPath,
  required: Bool,
) -> LiveResult {
  use value <- result.try(
    tree_kernel.read(context.state, path)
    |> result.map_error(tree_error.InvalidValue),
  )
  case value {
    None ->
      case required {
        True ->
          Error(
            tree_error.InvalidValue(tree_types.InvalidEdit(
              path,
              "Required node is absent",
            )),
          )
        False -> live_response(core, tree_live.Acquired(None))
      }
    Some(value) -> {
      use _ <- result.try(live_kind(value, CompositeKind))
      use reference <- result.try(
        tree_kernel.reference_at(context.state, path)
        |> result.map_error(tree_error.InvalidValue),
      )
      use #(anchors, anchor) <- result.try(live_anchor.acquire(
        core.live_anchors,
        view,
        reference,
      ))
      use anchors <- result.try(live_mark_preview(
        core,
        context,
        anchors,
        anchor,
        reference,
      ))
      live_response(
        Core(..core, live_anchors: anchors),
        tree_live.Acquired(
          Some(tree_live.NodeEvidence(
            anchor,
            tree_schema.value_identifier(value),
            value,
          )),
        ),
      )
    }
  }
}

fn live_mark_preview(
  core: Core,
  context: LiveContext,
  anchors: live_anchor.Registry,
  anchor: tree_live.AnchorToken,
  reference: forest.NodeRef,
) -> Result(live_anchor.Registry, tree_error.Error) {
  case core.active_tree_transaction {
    Some(#(address, selector, _, _))
      if address == context.address && selector == context.selector
    -> {
      use #(forest, checkout) <- result.try(
        resolve_tree_checkout(core, address, selector)
        |> result.map_error(live_core_error),
      )
      use base <- result.try(
        tree_branch.checkout_state(forest, checkout)
        |> result.map_error(tree_error.InvalidValue),
      )
      use status <- result.try(
        forest.reference_status(tree_kernel.visible_forest(base), reference)
        |> result.map_error(tree_error.InvalidValue),
      )
      case status {
        forest.DeletedNode -> live_anchor.mark_preview(anchors, anchor)
        forest.ForeignNode -> Error(tree_error.ForeignOrigin)
        forest.AttachedNode | forest.RemovedNode -> Ok(anchors)
      }
    }
    _ -> Ok(anchors)
  }
}

fn live_finish_preview(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(Core, CoreError) {
  use forest <- result.try(checkout_forest(core, address))
  use state <- result.try(selected_tree_state(core, address, selector))
  use anchors <- result.try(
    live_anchor.finish_preview(
      core.live_anchors,
      live_origin(core, address, forest),
      selector,
      tree_kernel.visible_forest(state),
      core.active_tree_transaction == None,
    )
    |> result.map_error(fn(error) {
      case error {
        tree_error.InvalidValue(error) | tree_error.InvalidSchema(error) ->
          TreeOperationFailed(address, error)
        _ ->
          TreeOperationFailed(
            address,
            tree_types.InvalidHistory(string.inspect(error)),
          )
      }
    }),
  )
  Ok(Core(..core, live_anchors: anchors))
}

fn live_sibling(
  core: Core,
  context: LiveContext,
  token: tree_live.ViewToken,
) -> Result(Nil, tree_error.Error) {
  let selector = tree_live.checkout(token)
  use _ <- result.try(
    case tree_live.view_matches(token, context.origin, selector) {
      True -> Ok(Nil)
      False -> Error(tree_error.ForeignOrigin)
    },
  )
  use _ <- result.try(
    dict.get(core.live_views, token)
    |> result.map_error(fn(_) { tree_error.ClosedTree }),
  )
  case tree_branch_status(core, context.address, selector) {
    BranchDisposed -> Error(tree_error.DisposedCheckout)
    DocumentBranch | BranchValid -> Ok(Nil)
  }
}

fn live_dispatch(
  core: Core,
  context: LiveContext,
  request: tree_live.Request,
) -> LiveResult {
  case request {
    tree_live.Fork(token) -> {
      use view <- result.try(live_view_schema(core, context, token))
      use #(core, id) <- result.try(
        fork_tree(core, context.address, context.selector, view)
        |> result.map_error(live_core_error),
      )
      live_bind(
        core,
        LiveContext(..context, selector: tree_types.LocalCheckout(id)),
        view,
      )
    }
    tree_live.Rebase(_, target) -> {
      use _ <- result.try(live_sibling(core, context, target))
      use #(core, events) <- result.try(
        rebase_tree_onto(
          core,
          context.address,
          context.selector,
          tree_live.checkout(target),
        )
        |> result.map_error(live_core_error),
      )
      Ok(#(core, tree_live.Done, events, []))
    }
    tree_live.Merge(_, source, dispose_source) -> {
      use _ <- result.try(live_sibling(core, context, source))
      use #(core, events, outbound) <- result.try(
        merge_tree(
          core,
          context.address,
          context.selector,
          tree_live.checkout(source),
          dispose_source,
        )
        |> result.map_error(live_core_error),
      )
      Ok(#(core, tree_live.Done, events, outbound))
    }
    tree_live.Begin(token, constraints) -> {
      use view <- result.try(live_view_schema(core, context, token))
      use _ <- result.try(case core.active_tree_transaction {
        Some(#(address, selector, _, _))
          if address != context.address || selector != context.selector
        ->
          Error(tree_error.TransactionConflict(
            "The transaction belongs to another tree or checkout",
          ))
        _ -> Ok(Nil)
      })
      use paths <- result.try(
        list.try_map(constraints, fn(anchor) {
          use #(path, _) <- result.try(live_reference(core, context, anchor))
          Ok(path)
        }),
      )
      use core <- result.try(
        begin_tree_transaction_on(
          core,
          context.address,
          context.selector,
          view,
          paths,
        )
        |> result.map_error(live_core_error),
      )
      live_response(core, tree_live.Done)
    }
    tree_live.Commit(_) -> {
      use #(core, events, outbound) <- result.try(
        commit_tree_transaction_on(core, context.address, context.selector)
        |> result.map_error(live_core_error),
      )
      Ok(#(core, tree_live.Done, events, outbound))
    }
    tree_live.RootRead(_) ->
      live_snapshot(core, tree_kernel.read(context.state, []))
    tree_live.RootReplace(_, value) ->
      live_edit(core, context, live_field_edit([], value))
    tree_live.RootAcquire(view, cardinality) -> {
      let actual =
        tree_schema.root_field_schema(tree_kernel.stored_schema(context.state))
      use _ <- result.try(
        case
          cardinality == actual.cardinality
          && {
            cardinality == tree_schema.Required
            || cardinality == tree_schema.Optional
          }
        {
          True -> Ok(Nil)
          False -> Error(tree_error.WrongCardinality)
        },
      )
      live_acquire(core, context, view, [], cardinality == tree_schema.Required)
    }
    tree_live.Read(anchor) -> {
      use #(_, value) <- result.try(live_reference(core, context, anchor))
      live_response(core, tree_live.Snapshot(Some(value)))
    }
    tree_live.Status(anchor) -> {
      use status <- result.try(live_anchor.status(
        core.live_anchors,
        context.origin,
        context.selector,
        anchor,
        tree_kernel.visible_forest(context.state),
      ))
      live_response(core, tree_live.ReferenceState(status))
    }
    tree_live.PropertyRead(anchor, proof) -> {
      use path <- result.try(live_property(core, context, anchor, proof))
      live_snapshot(core, tree_kernel.read(context.state, path))
    }
    tree_live.PropertySet(anchor, proof, value) -> {
      use path <- result.try(live_property(core, context, anchor, proof))
      use _ <- result.try(case proof.definition.cardinality {
        tree_schema.Identifier ->
          Error(
            tree_error.InvalidValue(tree_types.InvalidEdit(
              path,
              "Identifier property is read-only",
            )),
          )
        _ -> Ok(Nil)
      })
      live_edit(core, context, live_field_edit(path, value))
    }
    tree_live.ChildAcquire(anchor, proof) -> {
      use path <- result.try(live_property(core, context, anchor, proof))
      use _ <- result.try(case proof.definition.cardinality {
        tree_schema.Required | tree_schema.Optional -> Ok(Nil)
        _ -> Error(tree_error.WrongCardinality)
      })
      live_acquire(
        core,
        context,
        tree_live.anchor_view(anchor),
        path,
        proof.definition.cardinality == tree_schema.Required,
      )
    }
    tree_live.ArrayRemoveNode(source, item) -> {
      use source <- result.try(live_resolve(core, context, source))
      use item <- result.try(live_resolve(core, context, item))
      use edit <- result.try(
        node.resolve(context.state, source, node.RemoveNode(item))
        |> result.map_error(tree_error.InvalidValue),
      )
      live_edit(core, context, edit)
    }
    tree_live.ArrayMoveBefore(source, item, destination, before) -> {
      use source <- result.try(live_resolve(core, context, source))
      use item <- result.try(live_resolve(core, context, item))
      use destination <- result.try(live_resolve(core, context, destination))
      use before <- result.try(case before {
        None -> Ok(None)
        Some(anchor) -> live_resolve(core, context, anchor) |> result.map(Some)
      })
      use edit <- result.try(
        node.resolve(
          context.state,
          source,
          node.MoveNode(item, destination, before),
        )
        |> result.map_error(tree_error.InvalidValue),
      )
      live_edit(core, context, edit)
    }
    tree_live.ArrayRead(anchor, index) -> {
      use path <- result.try(live_path(core, context, anchor, ArrayKind))
      live_snapshot(core, tree_kernel.array_get(context.state, path, index))
    }
    tree_live.ArrayAcquire(anchor, index) -> {
      use path <- result.try(live_path(core, context, anchor, ArrayKind))
      use value <- result.try(
        tree_kernel.array_get(context.state, path, index)
        |> result.map_error(tree_error.InvalidValue),
      )
      case value {
        None -> live_response(core, tree_live.Acquired(None))
        Some(_) ->
          live_acquire(
            core,
            context,
            tree_live.anchor_view(anchor),
            list.append(path, [int.to_string(index)]),
            False,
          )
      }
    }
    tree_live.ArrayInsert(anchor, index, values) -> {
      use path <- result.try(live_path(core, context, anchor, ArrayKind))
      live_edit(core, context, tree_types.ArrayInsert(path, index, values))
    }
    tree_live.ArrayRemove(anchor, start, end) -> {
      use path <- result.try(live_path(core, context, anchor, ArrayKind))
      live_edit(core, context, tree_types.ArrayRemove(path, start, end))
    }
    tree_live.ArrayMove(source, start, end, destination, gap) -> {
      use source <- result.try(live_path(core, context, source, ArrayKind))
      use destination <- result.try(live_path(
        core,
        context,
        destination,
        ArrayKind,
      ))
      live_edit(
        core,
        context,
        tree_types.ArrayMove(source, start, end, destination, gap),
      )
    }
    tree_live.MapRead(anchor, key) -> {
      use path <- result.try(live_path(core, context, anchor, MapKind))
      live_snapshot(core, tree_kernel.map_get(context.state, path, key))
    }
    tree_live.MapAcquire(anchor, key) -> {
      use path <- result.try(live_path(core, context, anchor, MapKind))
      live_acquire(
        core,
        context,
        tree_live.anchor_view(anchor),
        list.append(path, [key]),
        False,
      )
    }
    tree_live.MapSet(anchor, key, value) -> {
      use path <- result.try(live_path(core, context, anchor, MapKind))
      live_edit(core, context, tree_types.MapSet(path, key, value))
    }
    tree_live.MapDelete(anchor, key) -> {
      use path <- result.try(live_path(core, context, anchor, MapKind))
      live_edit(core, context, tree_types.MapDelete(path, key))
    }
    tree_live.Narrow(anchor, identifiers) -> {
      use #(_, value) <- result.try(live_reference(core, context, anchor))
      let identifier = tree_schema.value_identifier(value)
      live_response(
        core,
        tree_live.Acquired(case list.contains(identifiers, identifier) {
          True -> Some(tree_live.NodeEvidence(anchor, identifier, value))
          False -> None
        }),
      )
    }
    tree_live.Bind(_)
    | tree_live.Inspect(_)
    | tree_live.Compatibility(_)
    | tree_live.BranchStatus(_)
    | tree_live.Upgrade(_)
    | tree_live.Abort(_)
    | tree_live.Revert(_, _)
    | tree_live.DisposeRevertible(_)
    | tree_live.RevertibleStatus(_)
    | tree_live.Close(_) ->
      Error(tree_error.RuntimeFailure("Unexpected live request"))
  }
}

pub fn tree_read(
  core: Core,
  address: String,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  tree_kernel.read(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_read_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  tree_kernel.read(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_retained_snapshot(
  core: Core,
  address: String,
) -> Result(TreeRetainedSnapshot, CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  use snapshot <- result.try(
    tree_kernel.snapshot(state)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  let compressor = case core.active_tree_transaction {
    Some(#(active_address, _, _, value)) if active_address == address ->
      Some(tree_branch.transaction_compressor(value))
    _ -> core.compressor
  }
  Ok(TreeRetainedSnapshot(snapshot, compressor))
}

pub fn tree_compatibility(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(tree_schema.Compatibility, CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  tree_kernel.compatibility(state, view)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_compatibility_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(tree_schema.Compatibility, CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  tree_kernel.compatibility(state, view)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_read_view(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_read_tree_channel(core, address, view))
  tree_kernel.read(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_read_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  tree_kernel.read(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_node_reference_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(Option(forest.NodeRef), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  use value <- result.try(
    tree_kernel.read(state, path)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  case value {
    None -> Ok(None)
    Some(_) ->
      tree_kernel.reference_at(state, path)
      |> result.map(Some)
      |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
  }
}

pub fn tree_node_read_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  relative_path: tree_types.FieldPath,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  use path <- result.try(
    tree_kernel.reference_path(state, reference)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  tree_kernel.read(state, list.append(path, relative_path))
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_node_child_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  relative_path: tree_types.FieldPath,
) -> Result(Option(forest.NodeRef), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  use path <- result.try(
    tree_kernel.reference_path(state, reference)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  let path = list.append(path, relative_path)
  use value <- result.try(
    tree_kernel.read(state, path)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  case value {
    None -> Ok(None)
    Some(_) ->
      tree_kernel.reference_at(state, path)
      |> result.map(Some)
      |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
  }
}

pub fn tree_node_array_references_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
) -> Result(List(forest.NodeRef), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  tree_kernel.array_references(state, reference)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_node_map_entries_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
) -> Result(List(#(String, tree_types.TreeValue)), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  use path <- result.try(
    tree_kernel.reference_path(state, reference)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  tree_kernel.map_entries(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_get(
  core: Core,
  address: String,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  tree_kernel.map_get(state, path, key)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_get_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  tree_kernel.map_get(state, path, key)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_get_view(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_read_tree_channel(core, address, view))
  tree_kernel.map_get(state, path, key)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_get_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  key: String,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  tree_kernel.map_get(state, path, key)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_entries(
  core: Core,
  address: String,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  tree_kernel.map_entries(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_entries_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  tree_kernel.map_entries(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_get(
  core: Core,
  address: String,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  tree_kernel.array_get(state, path, index)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_get_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  tree_kernel.array_get(state, path, index)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_get_view(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_read_tree_channel(core, address, view))
  tree_kernel.array_get(state, path, index)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_get_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
  index: Int,
) -> Result(Option(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  tree_kernel.array_get(state, path, index)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_values(
  core: Core,
  address: String,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  tree_kernel.array_values(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_values_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  tree_kernel.array_values(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_values_view(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_read_tree_channel(core, address, view))
  tree_kernel.array_values(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_array_values_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(tree_types.TreeValue), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  tree_kernel.array_values(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_entries_view(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), CoreError) {
  use state <- result.try(checked_read_tree_channel(core, address, view))
  tree_kernel.map_entries(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_map_entries_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  path: tree_types.FieldPath,
) -> Result(List(#(String, tree_types.TreeValue)), CoreError) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  tree_kernel.map_entries(state, path)
  |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
}

pub fn tree_history_evidence(
  core: Core,
  address: String,
) -> Result(Json, CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  let Core(last_seen_sequence_number:, ..) = core
  let compressor = case core.active_tree_transaction {
    Some(#(active_address, _, _, value)) if active_address == address ->
      Some(tree_branch.transaction_compressor(value))
    _ -> core.compressor
  }
  use compressor <- result.try(
    compressor
    |> option.to_result(TreeOperationFailed(
      address,
      tree_types.InvalidHistory(
        "tree history evidence requires an ID compressor",
      ),
    )),
  )
  let history.HistoryView(sequenced, pending, longest_branch_length) =
    tree_kernel.history_view(state)
  let history.HistorySnapshot(
    base,
    trunk,
    peers,
    sequence_number,
    minimum_sequence_number,
    _,
  ) = sequenced
  use pending <- result.try(
    list.try_map(pending, fn(commit) {
      use payload <- result.try(
        tree_runtime.encode_pending_commit(
          commit,
          state,
          last_seen_sequence_number,
          compressor,
        )
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(history_commit_evidence(commit, Some(payload)))
    }),
  )
  Ok(
    json.object([
      #(
        "storedSchema",
        tree_schema.stored_to_json(tree_kernel.stored_schema(state)),
      ),
      #(
        "visibleData",
        json.string(string.inspect(tree_kernel.visible_data(state))),
      ),
      #("base", json.string(string.inspect(base))),
      #("sequenceNumber", json.int(sequence_number)),
      #("minimumSequenceNumber", json.int(minimum_sequence_number)),
      #("longestBranchLength", json.int(longest_branch_length)),
      #("pending", json.array(pending, fn(commit) { commit })),
      #(
        "trunk",
        json.array(trunk, fn(entry) {
          let history.SequencedCommit(commit, point) = entry
          json.object([
            #("commit", history_commit_evidence(commit, None)),
            #("point", json.string(string.inspect(point))),
          ])
        }),
      ),
      #("peers", json.string(string.inspect(peers))),
    ]),
  )
}

fn history_commit_evidence(
  commit: history.Commit,
  payload: Option(Json),
) -> Json {
  let history.Commit(revision, originator, changeset) = commit
  json.object([
    #("revision", json.string(fluid_ids.stable_id_to_string(revision))),
    #("originatorId", json.string(fluid_ids.session_id_to_string(originator))),
    #(
      "changeset",
      json.object([
        #(
          "changeCount",
          json.int(list.length(shared_change.to_changes(changeset))),
        ),
        #("raw", json.string(string.inspect(changeset))),
        ..case payload {
          Some(value) -> [#("payload", value)]
          None -> []
        }
      ]),
    ),
  ])
}

fn checked_tree_channel(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(tree_kernel.TreeState, CoreError) {
  use state <- result.try(tree_channel(core, address))
  use _ <- result.try(
    tree_schema.can_view(tree_kernel.stored_schema(state), view)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  Ok(state)
}

fn checked_read_tree_channel(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(tree_kernel.TreeState, CoreError) {
  use state <- result.try(read_tree_channel(core, address))
  use _ <- result.try(case core.active_tree_transaction {
    Some(#(active_address, tree_types.DocumentCheckout, active_view, _))
      if active_address == address && active_view != view
    -> transaction_error(address, "tree transaction uses another view")
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    tree_schema.can_view(tree_kernel.stored_schema(state), view)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  Ok(state)
}

fn checked_selected_tree_state(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(tree_kernel.TreeState, CoreError) {
  use state <- result.try(selected_tree_state(core, address, selector))
  use _ <- result.try(case core.active_tree_transaction {
    Some(#(active_address, active_selector, active_view, _))
      if active_address == address
      && active_selector == selector
      && active_view != view
    -> transaction_error(address, "tree transaction uses another view")
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    tree_schema.can_view(tree_kernel.stored_schema(state), view)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  Ok(state)
}

fn read_tree_channel(
  core: Core,
  address: String,
) -> Result(tree_kernel.TreeState, CoreError) {
  case core.active_tree_transaction {
    Some(#(active_address, tree_types.DocumentCheckout, _, value))
      if active_address == address
    -> Ok(tree_branch.transaction_state(value))
    _ -> tree_channel(core, address)
  }
}

fn tree_channel(
  core: Core,
  address: String,
) -> Result(tree_kernel.TreeState, CoreError) {
  case find_channel(core, address) {
    Error(_) -> Error(UnknownChannel(address, core.last_seen_sequence_number))
    Ok(channel.TreeState(state)) -> Ok(state)
    Ok(other) ->
      Error(WrongChannelType(
        address,
        channel.TreeChannel,
        channel.channel_type(other),
      ))
  }
}

fn scoped_branch_change_events(
  address: String,
  events: List(tree_branch.BranchEvent),
) -> List(ScopedTreeEvent) {
  list.flat_map(events, fn(event) {
    let tree_branch.BranchEvent(selector, commit, changes) = event
    let commit_events = case commit {
      Some(commit) -> [
        #(
          address,
          selector,
          channel.TreeCommitApplied(
            commit.revision,
            tree_types.DefaultCommit,
            True,
            True,
          ),
        ),
      ]
      None -> []
    }
    list.append(
      commit_events,
      list.map(changes.events, fn(change) {
        #(address, selector, channel.TreeEvent(change))
      }),
    )
  })
}

fn unscoped_tree_events(
  events: List(ScopedTreeEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(event.0, event.2) })
}

fn register_tree_publications(
  core: Core,
  address: String,
  commits: List(history.Commit),
  scopes: List(tree_types.CheckoutSelector),
) -> Core {
  register_tree_revisions(
    core,
    address,
    list.map(commits, fn(commit) { commit.revision }),
    scopes,
  )
}

fn register_tree_revisions(
  core: Core,
  address: String,
  revisions: List(fluid_ids.StableId),
  scopes: List(tree_types.CheckoutSelector),
) -> Core {
  let existing =
    dict.get(core.tree_publication_scopes, address)
    |> result.unwrap([])
  let entries =
    list.fold(revisions, existing, fn(entries, revision) {
      case list.find(entries, fn(entry) { entry.0 == revision }) {
        Ok(_) ->
          list.map(entries, fn(entry) {
            case entry.0 == revision {
              True -> #(entry.0, list.unique(list.append(entry.1, scopes)))
              False -> entry
            }
          })
        Error(_) -> list.append(entries, [#(revision, scopes)])
      }
    })
  Core(..core, tree_publication_scopes: case entries {
    [] -> dict.delete(core.tree_publication_scopes, address)
    _ -> dict.insert(core.tree_publication_scopes, address, entries)
  })
}

fn remove_tree_publication_scope(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Core {
  let entries =
    dict.get(core.tree_publication_scopes, address)
    |> result.unwrap([])
    |> list.filter_map(fn(entry) {
      let scopes = list.filter(entry.1, fn(current) { current != selector })
      case scopes {
        [] -> Error(Nil)
        _ -> Ok(#(entry.0, scopes))
      }
    })
  Core(..core, tree_publication_scopes: case entries {
    [] -> dict.delete(core.tree_publication_scopes, address)
    _ -> dict.insert(core.tree_publication_scopes, address, entries)
  })
}

fn prune_tree_scopes(core: Core) -> Core {
  let scopes =
    list.fold(
      core.channel_order,
      core.tree_publication_scopes,
      fn(scopes, address) {
        case dict.get(core.tree_checkouts, address) {
          Error(_) -> scopes
          Ok(forest) -> {
            let entries =
              dict.get(scopes, address)
              |> result.unwrap([])
              |> list.filter_map(fn(entry) {
                let selectors =
                  list.filter(entry.1, fn(selector) {
                    tree_branch.checkout_contains_revision(
                      forest,
                      selector,
                      entry.0,
                    )
                  })
                case selectors {
                  [] -> Error(Nil)
                  _ -> Ok(#(entry.0, selectors))
                }
              })
            case entries {
              [] -> dict.delete(scopes, address)
              _ -> dict.insert(scopes, address, entries)
            }
          }
        }
      },
    )
  let #(views, anchors) =
    list.fold(
      dict.to_list(core.live_views),
      #(core.live_views, core.live_anchors),
      fn(acc, entry) {
        let #(views, anchors) = acc
        let #(address, selector, _) = entry.1
        case tree_branch_status(core, address, selector) {
          BranchDisposed -> #(
            dict.delete(views, entry.0),
            live_anchor.close(anchors, entry.0),
          )
          DocumentBranch | BranchValid -> acc
        }
      },
    )
  Core(
    ..core,
    tree_publication_scopes: scopes,
    live_views: views,
    live_anchors: anchors,
  )
}

fn registered_checkout_revisions(
  core: Core,
  address: String,
  forest: tree_branch.Forest,
  selector: tree_types.CheckoutSelector,
) -> List(fluid_ids.StableId) {
  dict.get(core.tree_publication_scopes, address)
  |> result.unwrap([])
  |> list.filter_map(fn(entry) {
    case tree_branch.checkout_contains_revision(forest, selector, entry.0) {
      True -> Ok(entry.0)
      False -> Error(Nil)
    }
  })
}

pub fn submit_tree_edits_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  edits: List(tree_types.Edit),
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use _ <- result.try(case edits {
    [] -> Error(EmptyTreeEditBatch)
    _ -> Ok(Nil)
  })
  use #(forest, checkout) <- result.try(resolve_tree_checkout(
    core,
    address,
    selector,
  ))
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree channel has no document compressor",
    )),
  )
  case core.active_tree_transaction {
    Some(#(active_address, active_selector, view, transaction))
      if active_address == address && active_selector == selector
    -> {
      use transaction <- result.try(
        list.try_fold(edits, #(transaction, compressor), fn(current, edit) {
          use transaction <- result.try(
            tree_branch.transaction_apply_with_compressor(
              current.0,
              edit,
              current.1,
            ),
          )
          Ok(#(transaction, tree_branch.transaction_compressor(transaction)))
        })
        |> result.map(fn(value) { value.0 })
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(
        #(
          Core(
            ..core,
            compressor: Some(tree_branch.transaction_compressor(transaction)),
            active_tree_transaction: Some(#(
              address,
              selector,
              view,
              transaction,
            )),
          ),
          [],
          [],
        ),
      )
    }
    Some(#(active_address, _, _, _)) if active_address != address ->
      transaction_error(address, "tree transaction uses another tree")
    _ ->
      submit_tree_edits_on_now(
        core,
        address,
        selector,
        forest,
        checkout,
        edits,
        compressor,
      )
  }
}

fn submit_tree_edits_on_now(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  forest: tree_branch.Forest,
  checkout: tree_branch.Checkout,
  edits: List(tree_types.Edit),
  compressor: fluid_ids.Compressor,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use before <- result.try(
    tree_branch.checkout_state(forest, checkout)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use #(forest, compressor, commits, branch_events) <- result.try(
    list.try_fold(edits, #(forest, compressor, [], []), fn(acc, edit) {
      let #(forest, compressor, commits, events) = acc
      use authored <- result.try(
        tree_branch.author(forest, checkout, edit, compressor)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(#(
        authored.forest,
        authored.compressor,
        case authored.commit {
          Some(commit) -> list.append(commits, [commit])
          None -> commits
        },
        list.append(events, authored.events),
      ))
    }),
  )
  use core <- result.try(install_checkout_forest(
    core,
    address,
    forest,
    compressor,
  ))
  use <- bool.guard(list.is_empty(commits), Ok(#(core, [], [])))
  let core = register_tree_publications(core, address, commits, [selector])
  let scoped = scoped_branch_change_events(address, branch_events)
  case selector {
    tree_types.LocalCheckout(_) -> Ok(#(core, scoped, []))
    tree_types.DocumentCheckout -> {
      use route <- result.try(
        fluid_container.route_from_path("/" <> address)
        |> result.map_error(ContainerOperationFailed),
      )
      use state <- result.try(tree_channel(core, address))
      use before_value <- result.try(
        tree_kernel.read(before, [])
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      use after_value <- result.try(
        tree_kernel.read(state, [])
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      let array_changed =
        list.any(branch_events, fn(event) { event.changes.array_changed })
      let events = case before_value == after_value && !array_changed {
        True -> []
        False -> [
          #(address, channel.TreeEvent(tree_kernel.TreeChanged(True))),
        ]
      }
      use #(core, events, outbound) <- result.try(submit_tree_commits(
        core,
        address,
        route,
        state,
        compressor,
        commits,
        events,
        tree_types.DefaultCommit,
        True,
      ))
      Ok(#(
        core,
        list.map(events, fn(event) {
          #(event.0, tree_types.DocumentCheckout, event.1)
        }),
        outbound,
      ))
    }
  }
}

pub fn submit_tree_edits(
  core: Core,
  address: String,
  edits: List(tree_types.Edit),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use #(core, events, outbound) <- result.try(submit_tree_edits_on(
    core,
    address,
    tree_types.DocumentCheckout,
    edits,
  ))
  Ok(#(core, unscoped_tree_events(events), outbound))
}

pub fn rebase_tree_onto(
  core: Core,
  address: String,
  source_selector: tree_types.CheckoutSelector,
  target_selector: tree_types.CheckoutSelector,
) -> Result(#(Core, List(ScopedTreeEvent)), CoreError) {
  use #(forest, source) <- result.try(resolve_tree_checkout(
    core,
    address,
    source_selector,
  ))
  use #(_, target) <- result.try(resolve_tree_checkout(
    core,
    address,
    target_selector,
  ))
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree channel has no document compressor",
    )),
  )
  use #(reconciled, compressor) <- result.try(
    tree_branch.rebase_with_compressor(forest, source, target, compressor)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(install_checkout_forest(
    core,
    address,
    reconciled.forest,
    compressor,
  ))
  Ok(#(core, scoped_branch_change_events(address, reconciled.events)))
}

pub fn merge_tree(
  core: Core,
  address: String,
  target_selector: tree_types.CheckoutSelector,
  source_selector: tree_types.CheckoutSelector,
  dispose_source: Bool,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use #(forest, target) <- result.try(resolve_tree_checkout(
    core,
    address,
    target_selector,
  ))
  use #(_, source) <- result.try(resolve_tree_checkout(
    core,
    address,
    source_selector,
  ))
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree channel has no document compressor",
    )),
  )
  let registered =
    registered_checkout_revisions(core, address, forest, source_selector)
  use #(reconciled, compressor) <- result.try(
    tree_branch.merge_with_compressor(
      forest,
      target,
      source,
      dispose_source,
      compressor,
    )
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(install_checkout_forest(
    core,
    address,
    reconciled.forest,
    compressor,
  ))
  let core =
    register_tree_revisions(core, address, registered, [
      source_selector,
      target_selector,
    ])
  let core =
    register_tree_publications(core, address, reconciled.commits, [
      source_selector,
      target_selector,
    ])
  let core = case dispose_source {
    True ->
      remove_tree_publication_scope(core, address, source_selector)
      |> prune_tree_scopes
    False -> core
  }
  let scoped = scoped_branch_change_events(address, reconciled.events)
  case target_selector, reconciled.commits {
    tree_types.LocalCheckout(_), _ | _, [] -> Ok(#(core, scoped, []))
    tree_types.DocumentCheckout, commits -> {
      use route <- result.try(
        fluid_container.route_from_path("/" <> address)
        |> result.map_error(ContainerOperationFailed),
      )
      use state <- result.try(tree_channel(core, address))
      use #(core, events, outbound) <- result.try(submit_tree_commits(
        core,
        address,
        route,
        state,
        compressor,
        commits,
        unscoped_tree_events(
          list.filter(scoped, fn(event) {
            case event.2 {
              channel.TreeEvent(_) -> True
              _ -> False
            }
          }),
        ),
        tree_types.DefaultCommit,
        True,
      ))
      Ok(#(
        core,
        list.map(events, fn(event) {
          #(event.0, tree_types.DocumentCheckout, event.1)
        }),
        outbound,
      ))
    }
  }
}

pub fn submit_tree_edits_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  edits: List(tree_types.Edit),
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use _ <- result.try(case core.active_tree_transaction {
    Some(#(active_address, _, _, _)) if active_address != address ->
      transaction_error(address, "tree transaction uses another tree")
    Some(#(_, active_selector, active_view, _))
      if active_selector == selector && active_view != view
    -> transaction_error(address, "tree transaction uses another view")
    _ ->
      checked_selected_tree_state(core, address, selector, view)
      |> result.map(fn(_) { Nil })
  })
  submit_tree_edits_on(core, address, selector, edits)
}

pub fn submit_tree_node_edit_view_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  reference: forest.NodeRef,
  edit: node.Edit,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use state <- result.try(checked_selected_tree_state(
    core,
    address,
    selector,
    view,
  ))
  use operation <- result.try(
    node.resolve(state, reference, edit)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  submit_tree_edits_view_on(core, address, selector, view, [operation])
}

pub fn submit_tree_edits_view(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  edits: List(tree_types.Edit),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use _ <- result.try(case core.active_tree_transaction {
    Some(#(active_address, _, _, _)) if active_address != address ->
      transaction_error(address, "tree transaction uses another tree")
    Some(#(active_address, tree_types.DocumentCheckout, active_view, _))
      if active_address == address && active_view != view
    -> transaction_error(address, "tree transaction uses another view")
    _ -> checked_tree_channel(core, address, view) |> result.map(fn(_) { Nil })
  })
  submit_tree_edits(core, address, edits)
}

pub fn begin_tree_transaction(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
  constraints: List(tree_types.FieldPath),
) -> Result(Core, CoreError) {
  begin_tree_transaction_on(
    core,
    address,
    tree_types.DocumentCheckout,
    view,
    constraints,
  )
}

pub fn begin_tree_transaction_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
  constraints: List(tree_types.FieldPath),
) -> Result(Core, CoreError) {
  case core.active_tree_transaction {
    Some(#(active_address, active_selector, _, _))
      if active_address != address || active_selector != selector
    -> transaction_error(address, "tree transaction uses another tree")
    Some(#(_, _, active_view, _)) if active_view != view ->
      transaction_error(address, "tree transaction uses another view")
    Some(#(_, _, _, value)) -> {
      use targets <- result.try(resolve_transaction_constraints(
        tree_branch.transaction_state(value),
        address,
        constraints,
      ))
      use value <- result.try(
        tree_branch.transaction_begin_nested_with_constraints(value, targets)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(
        Core(
          ..core,
          active_tree_transaction: Some(#(address, selector, view, value)),
        ),
      )
    }
    None -> {
      use #(forest, checkout) <- result.try(resolve_tree_checkout(
        core,
        address,
        selector,
      ))
      use state <- result.try(selected_tree_state(core, address, selector))
      use _ <- result.try(
        tree_schema.can_view(tree_kernel.stored_schema(state), view)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      use compressor <- result.try(case core.compressor {
        Some(compressor) -> Ok(compressor)
        None ->
          Error(BadBootstrapSeed("tree channel has no document compressor"))
      })
      use targets <- result.try(resolve_transaction_constraints(
        state,
        address,
        constraints,
      ))
      use #(forest, value) <- result.try(
        tree_branch.begin_transaction(forest, checkout, compressor, targets)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      let core =
        Core(
          ..core,
          tree_checkouts: dict.insert(core.tree_checkouts, address, forest),
          active_tree_transaction_checkouts: Some(core.tree_checkouts),
        )
      Ok(
        Core(
          ..core,
          active_tree_transaction: Some(#(address, selector, view, value)),
        ),
      )
    }
  }
}

pub fn commit_tree_transaction(
  core: Core,
  address: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use #(core, events, outbound) <- result.try(commit_tree_transaction_on(
    core,
    address,
    tree_types.DocumentCheckout,
  ))
  Ok(#(core, unscoped_tree_events(events), outbound))
}

pub fn commit_tree_transaction_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use #(core, events, outbound) <- result.try(do_commit_tree_transaction_on(
    core,
    address,
    selector,
  ))
  use core <- result.try(live_finish_preview(core, address, selector))
  Ok(#(core, events, outbound))
}

fn do_commit_tree_transaction_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use #(view, value) <- result.try(active_tree_transaction(
    core,
    address,
    selector,
  ))
  case tree_branch.transaction_depth(value) > 1 {
    True -> {
      use value <- result.try(
        tree_branch.transaction_commit_nested(value)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(
        #(
          Core(
            ..core,
            active_tree_transaction: Some(#(address, selector, view, value)),
          ),
          [],
          [],
        ),
      )
    }
    False -> {
      use forest <- result.try(checkout_forest(core, address))
      use compressor <- result.try(
        core.compressor
        |> option.to_result(BadBootstrapSeed(
          "tree channel has no document compressor",
        )),
      )
      use finished <- result.try(
        tree_branch.finish_transaction(forest, value, compressor)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      case finished {
        tree_branch.TransactionNoCommit(forest, compressor) -> {
          use core <- result.try(install_checkout_forest(
            Core(
              ..core,
              active_tree_transaction: None,
              active_tree_transaction_checkouts: None,
            ),
            address,
            forest,
            compressor,
          ))
          Ok(#(core, [], []))
        }
        tree_branch.TransactionCommit(forest, commit, branch_events, compressor) -> {
          use core <- result.try(install_checkout_forest(
            Core(
              ..core,
              active_tree_transaction: None,
              active_tree_transaction_checkouts: None,
            ),
            address,
            forest,
            compressor,
          ))
          let core =
            register_tree_publications(core, address, [commit], [selector])
          let scoped = scoped_branch_change_events(address, branch_events)
          use <- bool.guard(
            selector != tree_types.DocumentCheckout,
            Ok(#(core, scoped, [])),
          )
          use route <- result.try(
            fluid_container.route_from_path("/" <> address)
            |> result.map_error(ContainerOperationFailed),
          )
          use state <- result.try(tree_channel(core, address))
          use #(core, events, outbound) <- result.try(submit_tree_commits(
            core,
            address,
            route,
            state,
            compressor,
            [commit],
            unscoped_tree_events(
              list.filter(scoped, fn(event) {
                case event.2 {
                  channel.TreeEvent(_) -> True
                  _ -> False
                }
              }),
            ),
            tree_types.DefaultCommit,
            True,
          ))
          Ok(#(
            core,
            list.map(events, fn(event) {
              #(event.0, tree_types.DocumentCheckout, event.1)
            }),
            outbound,
          ))
        }
      }
    }
  }
}

pub fn abort_tree_transaction(
  core: Core,
  address: String,
) -> Result(#(Core, List(#(String, ChannelEvent))), CoreError) {
  use #(core, events) <- result.try(abort_tree_transaction_on(
    core,
    address,
    tree_types.DocumentCheckout,
  ))
  Ok(#(core, unscoped_tree_events(events)))
}

pub fn abort_tree_transaction_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(#(Core, List(ScopedTreeEvent)), CoreError) {
  use #(core, events) <- result.try(do_abort_tree_transaction_on(
    core,
    address,
    selector,
  ))
  use core <- result.try(live_finish_preview(core, address, selector))
  Ok(#(core, events))
}

fn do_abort_tree_transaction_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(#(Core, List(ScopedTreeEvent)), CoreError) {
  use #(view, value) <- result.try(active_tree_transaction(
    core,
    address,
    selector,
  ))
  case tree_branch.transaction_depth(value) > 1 {
    True -> {
      use value <- result.try(
        tree_branch.transaction_abort_nested(value)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(
        #(
          Core(
            ..core,
            active_tree_transaction: Some(#(address, selector, view, value)),
          ),
          [],
        ),
      )
    }
    False -> {
      use forest <- result.try(checkout_forest(core, address))
      use compressor <- result.try(
        core.compressor
        |> option.to_result(BadBootstrapSeed(
          "tree channel has no document compressor",
        )),
      )
      use #(aborted, compressor) <- result.try(
        tree_branch.abort_transaction(forest, value, compressor)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      case
        tree_branch.transaction_has_independent_forest_changes(value, forest)
      {
        True -> {
          use core <- result.try(install_checkout_forest(
            Core(
              ..core,
              active_tree_transaction: None,
              active_tree_transaction_checkouts: None,
            ),
            address,
            aborted,
            compressor,
          ))
          Ok(#(core, []))
        }
        False ->
          case core.active_tree_transaction_checkouts {
            Some(checkouts) -> {
              let tree_checkouts = case
                dict.delete(core.tree_checkouts, address)
                == dict.delete(checkouts, address)
              {
                True -> checkouts
                False ->
                  case dict.get(checkouts, address) {
                    Ok(original) ->
                      dict.insert(core.tree_checkouts, address, original)
                    Error(Nil) -> core.tree_checkouts
                  }
              }
              use core <- result.try(install_checkout_forest(
                Core(
                  ..core,
                  active_tree_transaction: None,
                  active_tree_transaction_checkouts: None,
                  tree_checkouts: tree_checkouts,
                ),
                address,
                aborted,
                compressor,
              ))
              Ok(#(core, []))
            }
            None ->
              transaction_error(
                address,
                "tree transaction lacks its original checkout state",
              )
          }
      }
    }
  }
}

pub fn tree_transaction_depth(core: Core) -> Int {
  case core.active_tree_transaction {
    Some(#(_, _, _, value)) -> tree_branch.transaction_depth(value)
    None -> 0
  }
}

pub fn submit_tree_upgrade(
  core: Core,
  address: String,
  view: tree_schema.ViewSchema,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use _ <- result.try(require_no_tree_transaction(core, "schema upgrade"))
  use state <- result.try(tree_channel(core, address))
  use compressor <- result.try(case core.compressor {
    Some(compressor) -> Ok(compressor)
    None -> Error(BadBootstrapSeed("tree channel has no document compressor"))
  })
  use #(state, commit, events, compressor) <- result.try(
    tree_runtime.author_upgrade(state, view, compressor)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  case commit {
    None -> Ok(#(core, [], []))
    Some(commit) -> {
      use route <- result.try(
        fluid_container.route_from_path("/" <> address)
        |> result.map_error(ContainerOperationFailed),
      )
      submit_tree_commits(
        core,
        address,
        route,
        state,
        compressor,
        [commit],
        list.map(events.events, fn(event) {
          #(address, channel.TreeEvent(event))
        }),
        tree_types.DefaultCommit,
        False,
      )
    }
  }
}

pub fn submit_tree_upgrade_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  view: tree_schema.ViewSchema,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  case selector {
    tree_types.LocalCheckout(_) -> {
      use _ <- result.try(resolve_tree_checkout(core, address, selector))
      Error(TreeOperationFailed(
        address,
        tree_types.UnsupportedFeature(
          "branch schema",
          "schema authoring on a local checkout",
        ),
      ))
    }
    tree_types.DocumentCheckout -> {
      use #(core, events, outbound) <- result.try(submit_tree_upgrade(
        core,
        address,
        view,
      ))
      Ok(#(
        core,
        list.map(events, fn(event) {
          #(event.0, tree_types.DocumentCheckout, event.1)
        }),
        outbound,
      ))
    }
  }
}

fn resolve_transaction_constraints(
  state: tree_kernel.TreeState,
  address: String,
  constraints: List(tree_types.FieldPath),
) -> Result(List(tree_change.ConstraintTarget), CoreError) {
  list.try_map(constraints, fn(path) {
    tree_kernel.resolve_constraint(state, path)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
  })
}

fn active_tree_transaction(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
) -> Result(#(tree_schema.ViewSchema, tree_branch.BranchTransaction), CoreError) {
  case core.active_tree_transaction {
    None -> transaction_error(address, "tree transaction is not active")
    Some(#(active_address, active_selector, _, _))
      if active_address != address || active_selector != selector
    -> transaction_error(address, "tree transaction uses another tree")
    Some(#(_, _, view, value)) -> Ok(#(view, value))
  }
}

fn require_no_tree_transaction(
  core: Core,
  operation: String,
) -> Result(Nil, CoreError) {
  case core.active_tree_transaction {
    Some(#(address, _, _, _)) ->
      transaction_error(address, "tree transaction blocks " <> operation)
    None -> Ok(Nil)
  }
}

fn transaction_error(address: String, detail: String) -> Result(a, CoreError) {
  Error(TreeOperationFailed(address, tree_types.InvalidHistory(detail)))
}

pub fn retain_tree_revertible(
  core: Core,
  address: String,
  revision: fluid_ids.StableId,
  kind: tree_types.TreeCommitKind,
) -> Result(#(Core, tree_types.RevertibleId), CoreError) {
  use state <- result.try(tree_channel(core, address))
  use #(state, id) <- result.try(
    tree_kernel.retain_revertible(state, revision, kind)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(
    put_tree_channel(core, address, state)
    |> sync_tree_checkouts,
  )
  Ok(#(core, id))
}

pub fn retain_tree_revertible_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  revision: fluid_ids.StableId,
  kind: tree_types.TreeCommitKind,
) -> Result(#(Core, tree_types.RevertibleId), CoreError) {
  use #(forest, checkout) <- result.try(resolve_tree_checkout(
    core,
    address,
    selector,
  ))
  use #(forest, revertible) <- result.try(
    tree_branch.retain_revertible(forest, checkout, revision, kind)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(install_checkout_forest_state(core, address, forest))
  Ok(#(core, tree_branch.revertible_id(revertible)))
}

pub fn tree_revertible_is_valid(
  core: Core,
  address: String,
  id: tree_types.RevertibleId,
) -> Bool {
  case tree_channel(core, address) {
    Ok(state) -> tree_kernel.revertible_is_valid(state, id)
    Error(_) -> False
  }
}

pub fn tree_revertible_is_valid_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  id: tree_types.RevertibleId,
) -> Bool {
  case resolve_tree_checkout(core, address, selector) {
    Error(_) -> False
    Ok(#(forest, checkout)) ->
      case tree_branch.revertible(forest, checkout, id) {
        Ok(revertible) -> tree_branch.revertible_is_valid(forest, revertible)
        Error(_) -> False
      }
  }
}

pub fn dispose_tree_revertible(
  core: Core,
  address: String,
  id: tree_types.RevertibleId,
) -> Result(Core, CoreError) {
  use state <- result.try(tree_channel(core, address))
  use state <- result.try(
    tree_kernel.dispose_revertible(state, id)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  trim_tree_retention(put_tree_channel(core, address, state), address)
}

pub fn dispose_tree_revertible_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  id: tree_types.RevertibleId,
) -> Result(Core, CoreError) {
  use #(forest, checkout) <- result.try(resolve_tree_checkout(
    core,
    address,
    selector,
  ))
  use revertible <- result.try(
    tree_branch.revertible(forest, checkout, id)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use forest <- result.try(
    tree_branch.dispose_revertible(forest, revertible)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(install_checkout_forest_state(core, address, forest))
  trim_tree_retention(core, address)
}

fn trim_tree_retention(core: Core, address: String) -> Result(Core, CoreError) {
  use state <- result.try(tree_channel(core, address))
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree channel has no document compressor",
    )),
  )
  let sequenced = tree_kernel.history_view(state).sequenced
  use #(state, compressor) <- result.try(
    tree_runtime.advance_document(
      state,
      sequenced.sequence_number,
      sequenced.minimum_sequence_number,
      compressor,
    )
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  put_tree_channel(Core(..core, compressor: Some(compressor)), address, state)
  |> sync_tree_checkouts
}

pub fn revert_tree_on(
  core: Core,
  address: String,
  selector: tree_types.CheckoutSelector,
  id: tree_types.RevertibleId,
) -> Result(
  #(Core, List(ScopedTreeEvent), List(wire.OutboundOperation)),
  CoreError,
) {
  use _ <- result.try(case core.active_tree_transaction {
    Some(#(active_address, active_selector, _, _))
      if active_address == address && active_selector == selector
    -> transaction_error(address, "checkout has an active transaction")
    Some(#(active_address, _, _, _)) if active_address != address ->
      transaction_error(address, "tree transaction uses another tree")
    _ -> Ok(Nil)
  })
  use #(forest, checkout) <- result.try(resolve_tree_checkout(
    core,
    address,
    selector,
  ))
  use revertible <- result.try(
    tree_branch.revertible(forest, checkout, id)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree channel has no document compressor",
    )),
  )
  use reverted <- result.try(
    tree_branch.revert(forest, revertible, compressor)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use forest <- result.try(
    tree_branch.dispose_revertible(reverted.forest, reverted.revertible)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use core <- result.try(install_checkout_forest(
    core,
    address,
    forest,
    reverted.compressor,
  ))
  let core =
    register_tree_publications(core, address, [reverted.commit], [selector])
  let scoped =
    scoped_branch_change_events(address, reverted.events)
    |> list.map(fn(event) {
      case event.2 {
        channel.TreeCommitApplied(revision, _, local, revertible) -> #(
          event.0,
          event.1,
          channel.TreeCommitApplied(revision, reverted.kind, local, revertible),
        )
        _ -> event
      }
    })
  use <- bool.guard(
    selector != tree_types.DocumentCheckout,
    Ok(#(core, scoped, [])),
  )
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  use state <- result.try(tree_channel(core, address))
  use #(core, events, outbound) <- result.try(submit_tree_commits(
    core,
    address,
    route,
    state,
    reverted.compressor,
    [reverted.commit],
    unscoped_tree_events(
      list.filter(scoped, fn(event) {
        case event.2 {
          channel.TreeEvent(_) -> True
          _ -> False
        }
      }),
    ),
    reverted.kind,
    True,
  ))
  Ok(#(
    core,
    list.map(events, fn(event) {
      #(event.0, tree_types.DocumentCheckout, event.1)
    }),
    outbound,
  ))
}

pub fn revert_tree(
  core: Core,
  address: String,
  id: tree_types.RevertibleId,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), wire.OutboundOperation),
  CoreError,
) {
  use _ <- result.try(require_no_tree_transaction(core, "revert"))
  use state <- result.try(tree_channel(core, address))
  use compressor <- result.try(case core.compressor {
    Some(compressor) -> Ok(compressor)
    None -> Error(BadBootstrapSeed("tree channel has no document compressor"))
  })
  use before <- result.try(
    tree_kernel.read(state, [])
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use #(state, commit, kind, changes, compressor) <- result.try(
    tree_runtime.author_revert(state, id, compressor)
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use after <- result.try(
    tree_kernel.read(state, [])
    |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
  )
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  let events = case before == after && !changes.array_changed {
    True -> []
    False -> [#(address, channel.TreeEvent(tree_kernel.TreeChanged(True)))]
  }
  use #(core, events, outbound) <- result.try(submit_tree_commits(
    core,
    address,
    route,
    state,
    compressor,
    [commit],
    events,
    kind,
    True,
  ))
  use outbound <- result.try(
    list.first(outbound)
    |> result.map_error(fn(_) {
      AckMismatch("tree revert produced no outbound operation")
    }),
  )
  Ok(#(core, events, outbound))
}

fn submit_tree_commits(
  core: Core,
  address: String,
  route: fluid_container.Route,
  state: tree_kernel.TreeState,
  compressor: fluid_ids.Compressor,
  commits: List(history.Commit),
  events: List(#(String, ChannelEvent)),
  kind: tree_types.TreeCommitKind,
  revertible: Bool,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  let applied_events =
    list.append(
      list.map(commits, fn(commit) {
        #(
          address,
          channel.TreeCommitApplied(commit.revision, kind, True, revertible),
        )
      }),
      events,
    )
  use <- bool.guard(dict.has_key(core.detached, address), {
    use forest <- result.try(checkout_forest(core, address))
    use forest <- result.try(
      tree_branch.update_document(forest, fn(_) { Ok(#(state, Nil)) })
      |> result.map(fn(value) { value.0 })
      |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
    )
    use core <- result.try(install_checkout_forest(
      core,
      address,
      forest,
      compressor,
    ))
    let settled_events =
      list.map(commits, fn(commit) {
        #(
          address,
          channel.TreeCommitSettled(
            commit.revision,
            tree_runtime.commit_outcome(commit.change),
          ),
        )
      })
    Ok(#(core, list.append(applied_events, settled_events), []))
  })
  let core = Core(..core, compressor: Some(compressor))
  use references <- result.try(references_for(core, address))
  use #(core, prepared) <- result.try(prepare_attachments(
    core,
    address,
    references,
  ))
  use compressor <- result.try(
    core.compressor
    |> option.to_result(BadBootstrapSeed(
      "tree channel has no document compressor",
    )),
  )
  let already_allocated =
    list.any(prepared, fn(message) {
      case message {
        fluid_container.IdAllocation(_) -> True
        _ -> False
      }
    })
  let #(compressor, range) = case already_allocated {
    True -> #(compressor, None)
    False -> fluid_ids.take_creation_range(compressor)
  }
  use encoded <- result.try(
    list.try_map(commits, fn(commit) {
      use contents <- result.try(
        tree_runtime.encode_commit(commit, state, compressor)
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(fluid_container.ChannelOperation(route, contents))
    }),
  )
  let kinds =
    list.append(
      case range {
        Some(allocation) -> [fluid_container.IdAllocation(allocation)]
        None -> []
      },
      list.append(prepared, encoded),
    )
  let batch_id = case kinds {
    [
      fluid_container.IdAllocation(fluid_ids.CreationRange(
        ids: Some(fluid_ids.RangeIds(local_id_ranges: [_, ..], ..)),
        ..,
      )),
      ..
    ] ->
      Some(
        core.client_id
        <> "_["
        <> int.to_string(core.next_client_sequence_number)
        <> "]",
      )
    _ -> None
  }
  let count = list.length(kinds)
  let grouped = count > 1
  let outer_metadata = case grouped {
    True ->
      Some(
        json.object(case batch_id {
          Some(batch_id) -> [
            #("batchId", json.string(batch_id)),
            #("groupedOpCount", json.int(count)),
          ]
          None -> [#("groupedOpCount", json.int(count))]
        }),
      )
    False -> None
  }
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      grouped,
      outer_metadata,
      list.index_map(kinds, fn(kind, index) {
        let metadata = case grouped, index {
          False, _ -> None
          True, 0 ->
            Some(
              json.object(case batch_id {
                Some(batch_id) -> [
                  #("batch", json.bool(True)),
                  #("batchId", json.string(batch_id)),
                ]
                None -> [#("batch", json.bool(True))]
              }),
            )
          True, index if index == count - 1 ->
            Some(json.object([#("batch", json.bool(False))]))
          _, _ -> None
        }
        fluid_container.ContainerMessage(kind, index, metadata)
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let csn = core.next_client_sequence_number
  let outbound =
    wire.OutboundOperation(
      csn,
      core.last_seen_sequence_number,
      "op",
      contents,
      outer_metadata,
    )
  use pending_items <- result.try(case prepared {
    [] -> Ok([])
    _ -> list.try_map(kinds, pending_tree_batch_item(core, csn, _))
  })
  let core =
    Core(
      ..core,
      channels: dict.insert(core.channels, address, channel.TreeState(state)),
      compressor: Some(compressor),
      prepared_attachments: [],
      next_client_sequence_number: csn + 1,
      in_flight: list.append(core.in_flight, [
        InFlightBatch(
          core.client_id,
          csn,
          core.last_seen_sequence_number,
          grouped,
          batch_id,
          kinds,
          pending_items,
        ),
      ]),
    )
  use core <- result.try(sync_tree_checkouts(core))
  Ok(#(core, applied_events, [outbound]))
}

fn pending_tree_batch_item(
  core: Core,
  csn: Int,
  item: fluid_container.MessageKind,
) -> Result(InFlight, CoreError) {
  case item {
    fluid_container.ChannelAttach(route, type_name, snapshot) -> {
      use address <- result.try(
        fluid_container.route_key(route)
        |> result.map_error(ContainerOperationFailed),
      )
      use snapshot <- result.try(decode_prepared_attach(
        core,
        route,
        type_name,
        snapshot,
      ))
      Ok(InFlightAttach(core.client_id, csn, address, snapshot))
    }
    _ ->
      Ok(
        InFlightBatch(
          core.client_id,
          csn,
          core.last_seen_sequence_number,
          False,
          None,
          [item],
          [],
        ),
      )
  }
}

/// Group pending operations without releasing client sequence reservations.
/// Summary proposals reserve numbers without adding in-flight entries.
pub fn coalesce_outbound_operations(
  core: Core,
  outbound: List(wire.OutboundOperation),
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  use #(core, outbound) <- result.try(coalesce_outbound(core, outbound))
  list.try_fold(outbound, #(core, []), fn(acc, operation) {
    let #(core, sent) = acc
    use #(core, operation) <- result.try(refresh_ot_outbound(core, operation))
    Ok(#(core, list.append(sent, [operation])))
  })
}

fn coalesce_outbound(
  core: Core,
  outbound: List(wire.OutboundOperation),
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  case outbound {
    [] -> Ok(#(core, outbound))
    [first, ..] -> {
      use batches <- result.try(
        list.try_map(outbound, fn(operation) {
          use _ <- result.try(seed_requirement(
            operation.operation_type == first.operation_type
              && operation.reference_sequence_number
              == first.reference_sequence_number,
            "cannot group different outbound operation contexts",
          ))
          fluid_container.decode(operation.contents, operation.metadata)
          |> result.map_error(ContainerOperationFailed)
        }),
      )
      use #(prefix, selected, suffix) <- result.try(select_outbound_in_flight(
        core,
        list.zip(outbound, batches),
      ))
      case outbound {
        [_] -> Ok(#(core, outbound))
        [_, _, ..] ->
          coalesce_selected_outbound(core, first, prefix, selected, suffix)
        [] -> Ok(#(core, outbound))
      }
    }
  }
}

fn has_ot_pending(entry: InFlight) -> Bool {
  case entry {
    InFlightOperation(operation: channel.JsonOtOperation(_), ..)
    | InFlightOperation(operation: channel.RichTextOtOperation(_), ..) -> True
    InFlightBatch(pending: pending, ..) -> list.any(pending, has_ot_pending)
    _ -> False
  }
}

fn refresh_ot_outbound(
  core: Core,
  outbound: wire.OutboundOperation,
) -> Result(#(Core, wire.OutboundOperation), CoreError) {
  use batch <- result.try(
    fluid_container.decode(outbound.contents, outbound.metadata)
    |> result.map_error(ContainerOperationFailed),
  )
  use #(prefix, selected, suffix) <- result.try(
    select_outbound_in_flight(core, [#(outbound, batch)]),
  )
  case selected, list.any(selected, has_ot_pending) {
    [entry], True -> {
      use updated <- result.try(refresh_ot_pending(core, entry))
      let assert InFlightBatch(items: kinds, ..) = updated
      use _ <- result.try(seed_requirement(
        list.length(kinds) == list.length(batch.messages),
        "OT send messages do not match pending state",
      ))
      let messages =
        list.map(list.zip(batch.messages, kinds), fn(pair) {
          fluid_container.ContainerMessage(..pair.0, kind: pair.1)
        })
      use contents <- result.try(
        fluid_container.encode_batch(
          fluid_container.DecodedBatch(..batch, messages: messages),
        )
        |> result.map_error(ContainerOperationFailed),
      )
      Ok(#(
        Core(..core, in_flight: list.append(prefix, [updated, ..suffix])),
        wire.OutboundOperation(
          ..outbound,
          contents: contents,
          reference_sequence_number: core.last_seen_sequence_number,
        ),
      ))
    }
    _, _ -> Ok(#(core, outbound))
  }
}

fn refresh_ot_pending(
  core: Core,
  entry: InFlight,
) -> Result(InFlight, CoreError) {
  case entry {
    InFlightBatch(client, csn, _, grouped, id, kinds, pending) -> {
      case pending {
        [] -> Ok(entry)
        _ -> {
          use _ <- result.try(seed_requirement(
            list.length(kinds) == list.length(pending),
            "OT send items do not match pending state",
          ))
          use updated <- result.try(
            list.try_map(list.zip(kinds, pending), fn(pair) {
              use item <- result.try(refresh_ot_pending(core, pair.1))
              case item, has_ot_pending(item) {
                InFlightOperation(address: address, operation: operation, ..),
                  True
                -> {
                  use encoded <- result.try(
                    wire_op.encode_channel_envelope(address, operation)
                    |> result.map_error(ContainerOperationFailed),
                  )
                  use decoded <- result.try(
                    fluid_container.decode(encoded, None)
                    |> result.map_error(ContainerOperationFailed),
                  )
                  let assert [fluid_container.ContainerMessage(kind: kind, ..)] =
                    decoded.messages
                  Ok(#(kind, item))
                }
                InFlightBatch(items: [kind], ..), _ -> Ok(#(kind, item))
                _, _ -> Ok(#(pair.0, item))
              }
            }),
          )
          Ok(InFlightBatch(
            client,
            csn,
            core.last_seen_sequence_number,
            grouped,
            id,
            list.map(updated, fn(pair) { pair.0 }),
            list.map(updated, fn(pair) { pair.1 }),
          ))
        }
      }
    }
    InFlightOperation(client, csn, address, operation, meta) -> {
      use operation <- result.try(
        current_send_operation(core, address, operation)
        |> result.map_error(ContainerOperationFailed),
      )
      Ok(InFlightOperation(client, csn, address, operation, meta))
    }
    _ -> Ok(entry)
  }
}

fn coalesce_selected_outbound(
  core: Core,
  first: wire.OutboundOperation,
  prefix: List(InFlight),
  selected: List(InFlight),
  suffix: List(InFlight),
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  use items <- result.try(coalesced_pending_items(
    core,
    selected,
    first.client_sequence_number,
  ))
  let items = deduplicate_allocation_pending(items)
  let kinds = list.map(items, fn(item) { item.0 })
  let count = list.length(kinds)
  let batch_id = case kinds {
    [
      fluid_container.IdAllocation(fluid_ids.CreationRange(
        ids: Some(fluid_ids.RangeIds(local_id_ranges: [_, ..], ..)),
        ..,
      )),
      ..
    ] ->
      Some(
        core.client_id
        <> "_["
        <> int.to_string(first.client_sequence_number)
        <> "]",
      )
    _ -> None
  }
  let metadata =
    Some(
      json.object(case batch_id {
        Some(batch_id) -> [
          #("batchId", json.string(batch_id)),
          #("groupedOpCount", json.int(count)),
        ]
        None -> [#("groupedOpCount", json.int(count))]
      }),
    )
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      True,
      metadata,
      list.index_map(kinds, fn(kind, index) {
        let boundary = case index {
          0 ->
            Some(
              json.object(case batch_id {
                Some(batch_id) -> [
                  #("batch", json.bool(True)),
                  #("batchId", json.string(batch_id)),
                ]
                None -> [#("batch", json.bool(True))]
              }),
            )
          index if index == count - 1 ->
            Some(json.object([#("batch", json.bool(False))]))
          _ -> None
        }
        fluid_container.ContainerMessage(kind, index, boundary)
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let pending = list.map(items, fn(item) { item.1 })
  let combined =
    InFlightBatch(
      core.client_id,
      first.client_sequence_number,
      first.reference_sequence_number,
      True,
      batch_id,
      kinds,
      pending,
    )
  Ok(
    #(Core(..core, in_flight: list.append(prefix, [combined, ..suffix])), [
      wire.OutboundOperation(
        first.client_sequence_number,
        first.reference_sequence_number,
        first.operation_type,
        contents,
        metadata,
      ),
    ]),
  )
}

fn coalesced_pending_items(
  core: Core,
  selected: List(InFlight),
  csn: Int,
) -> Result(List(#(fluid_container.MessageKind, InFlight)), CoreError) {
  selected
  |> list.try_fold([], fn(items, entry) {
    case entry {
      InFlightBatch(items: kinds, pending: [], ..) -> {
        use pending <- result.try(
          list.try_map(kinds, pending_tree_batch_item(core, csn, _)),
        )
        Ok(list.append(items, list.zip(kinds, pending)))
      }
      InFlightBatch(items: kinds, pending: pending, ..) -> {
        use _ <- result.try(seed_requirement(
          list.length(kinds) == list.length(pending),
          "outbound items do not match pending state",
        ))
        Ok(list.append(
          items,
          list.map(list.zip(kinds, pending), fn(item) {
            #(item.0, pending_with_kind(item.1, item.0, csn))
          }),
        ))
      }
      _ -> Error(AckMismatch("outbound operation has no batch pending state"))
    }
  })
}

fn pending_with_kind(
  entry: InFlight,
  kind: fluid_container.MessageKind,
  csn: Int,
) -> InFlight {
  case entry {
    InFlightBatch(
      client_id,
      _,
      reference_sequence_number,
      grouped,
      batch_id,
      _,
      pending,
    ) ->
      InFlightBatch(
        client_id,
        csn,
        reference_sequence_number,
        grouped,
        batch_id,
        [kind],
        list.map(pending, restamp_coalesced_in_flight(_, csn)),
      )
    _ -> restamp_coalesced_in_flight(entry, csn)
  }
}

fn deduplicate_allocation_pending(
  items: List(#(fluid_container.MessageKind, InFlight)),
) -> List(#(fluid_container.MessageKind, InFlight)) {
  let #(allocations, operations) =
    list.partition(items, fn(item) {
      case item.0 {
        fluid_container.IdAllocation(_) -> True
        _ -> False
      }
    })
  let has_attachment =
    list.any(operations, fn(item) {
      case item.0 {
        fluid_container.ChannelAttach(_, _, _)
        | fluid_container.DatastoreAttach(_, _) -> True
        _ -> False
      }
    })
  case allocations {
    [] -> operations
    _ if has_attachment ->
      list.append(merge_allocation_pending(allocations), operations)
    _ -> items
  }
}

fn merge_allocation_pending(
  items: List(#(fluid_container.MessageKind, InFlight)),
) -> List(#(fluid_container.MessageKind, InFlight)) {
  case items {
    [] | [_] -> items
    [
      #(fluid_container.IdAllocation(first), first_pending),
      #(fluid_container.IdAllocation(second), second_pending),
      ..rest
    ] ->
      case merge_creation_range(first, second) {
        Some(merged) -> {
          let kind = fluid_container.IdAllocation(merged)
          merge_allocation_pending([
            #(
              kind,
              pending_with_kind(
                first_pending,
                kind,
                in_flight_csn(first_pending),
              ),
            ),
            ..rest
          ])
        }
        None -> [
          #(fluid_container.IdAllocation(first), first_pending),
          ..merge_allocation_pending([
            #(fluid_container.IdAllocation(second), second_pending),
            ..rest
          ])
        ]
      }
    [first, ..rest] -> [first, ..merge_allocation_pending(rest)]
  }
}

fn in_flight_csn(entry: InFlight) -> Int {
  case entry {
    InFlightBatch(client_sequence_number: csn, ..)
    | InFlightOperation(client_sequence_number: csn, ..)
    | InFlightAttach(client_sequence_number: csn, ..) -> csn
  }
}

fn select_outbound_in_flight(
  core: Core,
  expected: List(#(wire.OutboundOperation, fluid_container.DecodedBatch)),
) -> Result(#(List(InFlight), List(InFlight), List(InFlight)), CoreError) {
  select_outbound_start(core, [], core.in_flight, expected)
}

fn select_outbound_start(
  core: Core,
  prefix: List(InFlight),
  remaining: List(InFlight),
  expected: List(#(wire.OutboundOperation, fluid_container.DecodedBatch)),
) -> Result(#(List(InFlight), List(InFlight), List(InFlight)), CoreError) {
  case remaining, expected {
    _, [] -> Ok(#(list.reverse(prefix), [], remaining))
    [], [_, ..] -> Error(AckMismatch("outbound operation has no pending state"))
    [entry, ..rest], [#(operation, batch), ..] ->
      case outbound_matches_in_flight(core, operation, batch, entry) {
        Error(error) -> Error(error)
        Ok(True) -> select_outbound_rest(core, prefix, [], remaining, expected)
        Ok(False) ->
          select_outbound_start(core, [entry, ..prefix], rest, expected)
      }
  }
}

fn select_outbound_rest(
  core: Core,
  prefix: List(InFlight),
  selected: List(InFlight),
  remaining: List(InFlight),
  expected: List(#(wire.OutboundOperation, fluid_container.DecodedBatch)),
) -> Result(#(List(InFlight), List(InFlight), List(InFlight)), CoreError) {
  case remaining, expected {
    _, [] -> Ok(#(list.reverse(prefix), list.reverse(selected), remaining))
    [], [_, ..] -> Error(AckMismatch("outbound operation has no pending state"))
    [entry, ..rest], [#(operation, batch), ..expected_rest] -> {
      use matches <- result.try(outbound_matches_in_flight(
        core,
        operation,
        batch,
        entry,
      ))
      use _ <- result.try(seed_requirement(
        matches,
        "outbound pending states are not contiguous",
      ))
      select_outbound_rest(
        core,
        prefix,
        [entry, ..selected],
        rest,
        expected_rest,
      )
    }
  }
}

fn outbound_matches_in_flight(
  core: Core,
  operation: wire.OutboundOperation,
  batch: fluid_container.DecodedBatch,
  entry: InFlight,
) -> Result(Bool, CoreError) {
  case entry {
    InFlightBatch(
      client_id,
      client_sequence_number,
      reference_sequence_number,
      grouped,
      batch_id,
      items,
      _,
    ) -> {
      let actual = list.map(batch.messages, fn(item) { item.kind })
      use same_items <- result.try(same_batch_items(core, actual, items))
      use actual_id <- result.try(case batch.metadata {
        None -> Ok(None)
        Some(value) ->
          json.parse(json.to_string(value), {
            use id <- decode.optional_field(
              "batchId",
              None,
              decode.map(decode.string, Some),
            )
            decode.success(id)
          })
          |> result.map_error(fn(_) {
            AckMismatch("invalid outer batch identity")
          })
      })
      Ok(
        client_id == core.client_id
        && operation.client_sequence_number == client_sequence_number
        && operation.reference_sequence_number == reference_sequence_number
        && operation.operation_type == "op"
        && batch.grouped == grouped
        && actual_id == batch_id
        && same_items,
      )
    }
    InFlightOperation(..) | InFlightAttach(..) -> Ok(False)
  }
}

pub fn outbound_contexts_compatible(
  queued: List(wire.OutboundOperation),
  outbound: List(wire.OutboundOperation),
) -> Bool {
  case queued, outbound {
    [], _ | _, [] -> True
    [first, ..], [next, ..] ->
      first.operation_type == next.operation_type
      && first.reference_sequence_number == next.reference_sequence_number
  }
}

pub fn outbound_has_attachment(
  outbound: List(wire.OutboundOperation),
) -> Result(Bool, CoreError) {
  outbound
  |> list.try_fold(False, fn(found, operation) {
    use batch <- result.try(
      fluid_container.decode(operation.contents, operation.metadata)
      |> result.map_error(ContainerOperationFailed),
    )
    Ok(
      found
      || list.any(batch.messages, fn(message) {
        case message.kind {
          fluid_container.ChannelAttach(_, _, _)
          | fluid_container.DatastoreAttach(_, _) -> True
          _ -> False
        }
      }),
    )
  })
}

fn merge_creation_range(
  first: fluid_ids.CreationRange,
  second: fluid_ids.CreationRange,
) -> Option(fluid_ids.CreationRange) {
  case first, second {
    fluid_ids.CreationRange(session_id, Some(first_ids)),
      fluid_ids.CreationRange(session_id: next_session, ids: Some(second_ids))
      if session_id == next_session
      && second_ids.first_gen_count
      == first_ids.first_gen_count + first_ids.count
      && first_ids.requested_cluster_size == second_ids.requested_cluster_size
    ->
      Some(fluid_ids.CreationRange(
        session_id,
        Some(fluid_ids.RangeIds(
          first_ids.first_gen_count,
          first_ids.count + second_ids.count,
          first_ids.requested_cluster_size,
          merge_local_ranges(list.append(
            first_ids.local_id_ranges,
            second_ids.local_id_ranges,
          )),
        )),
      ))
    _, _ -> None
  }
}

fn merge_local_ranges(ranges: List(#(Int, Int))) -> List(#(Int, Int)) {
  case ranges {
    [] | [_] -> ranges
    [#(start, count), #(next, next_count), ..rest] if next == start + count ->
      merge_local_ranges([#(start, count + next_count), ..rest])
    [first, ..rest] -> [first, ..merge_local_ranges(rest)]
  }
}

fn restamp_coalesced_in_flight(entry: InFlight, csn: Int) -> InFlight {
  case entry {
    InFlightBatch(
      client_id,
      _,
      reference_sequence_number,
      grouped,
      batch_id,
      items,
      pending,
    ) ->
      InFlightBatch(
        client_id,
        csn,
        reference_sequence_number,
        grouped,
        batch_id,
        items,
        list.map(pending, restamp_coalesced_in_flight(_, csn)),
      )
    InFlightOperation(client_id, _, address, operation, meta) ->
      InFlightOperation(client_id, csn, address, operation, meta)
    InFlightAttach(client_id, _, address, snapshot) ->
      InFlightAttach(client_id, csn, address, snapshot)
  }
}

pub fn set(
  core: Core,
  address: String,
  key: String,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation) = map_kernel.set(kernel, key, value)
      Ok(
        #(
          put_detached_channel(core, address, channel.MapState(kernel)),
          tag_map_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(_)) -> {
      // Attaching dependencies first can reshape `core.channels`, so re-read
      // the kernel afterwards (its own type cannot change underneath us).
      use #(core, attach_outbound) <- result.try(attach_dependencies(
        core,
        address,
        value,
      ))
      use located <- result.try(locate_map(core, address))
      let kernel = case located {
        Detached(kernel) | Attached(kernel) -> kernel
      }
      let #(kernel, events, operation) = map_kernel.set(kernel, key, value)
      use #(core, events, outbound) <- result.try(stamp_attached(
        core,
        address,
        channel.MapState(kernel),
        tag_map_events(address, events),
        channel.MapOperation(operation),
        channel.NoMeta,
      ))
      Ok(#(core, events, list.append(attach_outbound, outbound)))
    }
  }
}

pub fn delete(
  core: Core,
  address: String,
  key: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation) = map_kernel.delete(kernel, key)
      Ok(
        #(
          put_detached_channel(core, address, channel.MapState(kernel)),
          tag_map_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation) = map_kernel.delete(kernel, key)
      stamp_attached(
        core,
        address,
        channel.MapState(kernel),
        tag_map_events(address, events),
        channel.MapOperation(operation),
        channel.NoMeta,
      )
    }
  }
}

pub fn clear(
  core: Core,
  address: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation) = map_kernel.clear(kernel)
      Ok(
        #(
          put_detached_channel(core, address, channel.MapState(kernel)),
          tag_map_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation) = map_kernel.clear(kernel)
      stamp_attached(
        core,
        address,
        channel.MapState(kernel),
        tag_map_events(address, events),
        channel.MapOperation(operation),
        channel.NoMeta,
      )
    }
  }
}

pub fn increment(
  core: Core,
  address: String,
  amount: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_counter(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        counter_kernel.increment(kernel, amount)
      Ok(
        #(
          put_detached_channel(core, address, channel.CounterState(kernel)),
          tag_counter_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        counter_kernel.increment(kernel, amount)
      stamp_attached(
        core,
        address,
        channel.CounterState(kernel),
        tag_counter_events(address, events),
        channel.CounterOperation(operation),
        channel.CounterMeta(message_id),
      )
    }
  }
}

/// Apply a signed update to the PN-counter at `address` optimistically. That
/// update is an increment or a decrement. The optimistic lifecycle is the same
/// as for `increment`.
pub fn pn_counter_update(
  core: Core,
  address: String,
  amount: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_pn_counter(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        pn_counter_kernel.update(kernel, amount)
      Ok(
        #(
          put_detached_channel(core, address, channel.PnCounterState(kernel)),
          tag_pn_counter_events(address, events),
          [],
        ),
      )
    }

    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        pn_counter_kernel.update(kernel, amount)
      stamp_attached(
        core,
        address,
        channel.PnCounterState(kernel),
        tag_pn_counter_events(address, events),
        channel.PnCounterOperation(operation),
        channel.PnCounterMeta(message_id),
      )
    }
  }
}

/// Increment the grow-only counter at `address` optimistically. The amount
/// must not be negative. A refused edit changes nothing and sends nothing.
pub fn g_counter_increment(
  core: Core,
  address: String,
  amount: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use located <- result.try(locate_g_counter(core, address))
  case located {
    Detached(kernel) -> {
      use #(kernel, events, _operation, _message_id) <- result.try(
        g_counter_kernel.increment(kernel, amount)
        |> result.map_error(fn(error) {
          GCounterOperationFailed(
            address,
            g_counter_kernel.edit_error_text(error),
          )
        }),
      )
      Ok(
        #(
          put_detached_channel(core, address, channel.GCounterState(kernel)),
          tag_g_counter_events(address, events),
          [],
        ),
      )
    }

    Attached(kernel) -> {
      use #(kernel, events, operation, message_id) <- result.try(
        g_counter_kernel.increment(kernel, amount)
        |> result.map_error(fn(error) {
          GCounterOperationFailed(
            address,
            g_counter_kernel.edit_error_text(error),
          )
        }),
      )
      stamp_attached(
        core,
        address,
        channel.GCounterState(kernel),
        tag_g_counter_events(address, events),
        channel.GCounterOperation(operation),
        channel.GCounterMeta(message_id),
      )
    }
  }
}

/// Set the register optimistically. The timestamp is a wall-clock input;
/// the kernel advances it past every timestamp that this writer has seen.
pub fn lww_register_set(
  core: Core,
  address: String,
  value: String,
  timestamp: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use located <- result.try(locate_channel(core, address))
  let state = case located {
    Detached(state) | Attached(state) -> state
  }
  use kernel <- result.try(case state {
    channel.LwwRegisterState(kernel) -> Ok(kernel)
    other ->
      Error(WrongChannelType(
        address,
        expected: channel.LwwRegisterChannel,
        actual: channel.channel_type(other),
      ))
  })
  use #(kernel, events, operation, message_id) <- result.try(
    lww_register_kernel.set(kernel, value, timestamp)
    |> result.map_error(fn(error) {
      LwwRegisterOperationFailed(
        address,
        channel.lww_register_error_detail(error),
      )
    }),
  )
  let state = channel.LwwRegisterState(kernel)
  let events =
    list.map(events, fn(event) { #(address, channel.LwwRegisterEvent(event)) })
  case located {
    Detached(_) -> Ok(#(put_detached_channel(core, address, state), events, []))
    Attached(_) ->
      stamp_attached(
        core,
        address,
        state,
        events,
        channel.LwwRegisterOperation(operation),
        channel.LwwRegisterMeta(message_id),
      )
  }
}

pub fn lww_register_value(core: Core, address: String) -> Result(String, Nil) {
  case find_channel(core, address) {
    Ok(channel.LwwRegisterState(kernel)) ->
      Ok(lww_register_kernel.value(kernel))
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn lww_map_set(
  core: Core,
  address: String,
  key: String,
  value: String,
  timestamp: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  edit_lww_map(core, address, fn(kernel) {
    lww_map_kernel.set(kernel, key, value, timestamp)
  })
}

pub fn lww_map_remove(
  core: Core,
  address: String,
  key: String,
  timestamp: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  edit_lww_map(core, address, fn(kernel) {
    lww_map_kernel.remove(kernel, key, timestamp)
  })
}

fn edit_lww_map(
  core: Core,
  address: String,
  edit: fn(lww_map_kernel.LwwMapState) ->
    Result(
      #(
        lww_map_kernel.LwwMapState,
        List(lww_map_kernel.LwwMapEvent),
        lww_map_kernel.LwwMapOperation,
        Int,
      ),
      lww_map_kernel.KernelError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use located <- result.try(locate_channel(core, address))
  let state = case located {
    Detached(state) | Attached(state) -> state
  }
  use kernel <- result.try(case state {
    channel.LwwMapState(kernel) -> Ok(kernel)
    other ->
      Error(WrongChannelType(
        address,
        channel.LwwMapChannel,
        channel.channel_type(other),
      ))
  })
  use #(kernel, events, operation, message_id) <- result.try(
    edit(kernel)
    |> result.map_error(fn(error) {
      LwwMapOperationFailed(address, channel.lww_map_error_detail(error))
    }),
  )
  let state = channel.LwwMapState(kernel)
  let events =
    list.map(events, fn(event) { #(address, channel.LwwMapEvent(event)) })
  case located {
    Detached(_) -> Ok(#(put_detached_channel(core, address, state), events, []))
    Attached(_) ->
      stamp_attached(
        core,
        address,
        state,
        events,
        channel.LwwMapOperation(operation),
        channel.LwwMapMeta(message_id),
      )
  }
}

pub fn lww_map_get(
  core: Core,
  address: String,
  key: String,
) -> Result(String, Nil) {
  case find_channel(core, address) {
    Ok(channel.LwwMapState(kernel)) -> lww_map_kernel.get(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn lww_map_entries(core: Core, address: String) -> List(#(String, String)) {
  case find_channel(core, address) {
    Ok(channel.LwwMapState(kernel)) -> lww_map_kernel.entries(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn lww_map_keys(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.LwwMapState(kernel)) -> lww_map_kernel.keys(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn mv_register_set(
  core: Core,
  address: String,
  value: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.MvRegisterState(kernel)) -> {
      let #(kernel, events, _, _) = mv_register_kernel.set(kernel, value)
      Ok(
        #(
          put_detached_channel(core, address, channel.MvRegisterState(kernel)),
          list.map(events, fn(event) {
            #(address, channel.MvRegisterEvent(event))
          }),
          [],
        ),
      )
    }
    Attached(channel.MvRegisterState(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        mv_register_kernel.set(kernel, value)
      stamp_attached(
        core,
        address,
        channel.MvRegisterState(kernel),
        list.map(events, fn(event) {
          #(address, channel.MvRegisterEvent(event))
        }),
        channel.MvRegisterOperation(operation),
        channel.MvRegisterMeta(message_id),
      )
    }
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.MvRegisterChannel,
        actual: channel.channel_type(other),
      ))
  }
}

pub fn mv_register_values(
  core: Core,
  address: String,
) -> Result(List(String), Nil) {
  case find_channel(core, address) {
    Ok(channel.MvRegisterState(kernel)) -> Ok(mv_register_kernel.values(kernel))
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// PactMap edits
// ─────────────────────────────────────────────────────────────────────────────

/// Propose `value` for `key` in the PactMap at `address`. `value` is a JSON
/// payload, or `None` for a delete. Unlike an optimistic kernel, a consensus
/// PactMap does **not** apply the value locally. The kernel returns the
/// operation to submit, or a `ProposeError` value when a value is already
/// pending for the key, which changes nothing. The value takes effect when the
/// `Set` operation sequences. The released-operations loop emits the `Accept`
/// operation of the setter by itself.
pub fn pact_map_set(
  core: Core,
  address: String,
  key: String,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  pact_map_submit(core, address, fn(kernel) {
    pact_map_kernel.set(
      kernel,
      key,
      Some(value),
      core.last_seen_sequence_number,
    )
  })
}

/// Propose a delete for `key` in the PactMap at `address`. A delete writes a
/// tombstone. This function submits an operation only, the same as
/// `pact_map_set`, and the delete takes effect when that operation sequences. A
/// `ProposeError` value from the kernel changes nothing. The kernel gives that
/// result when a value is already pending, when the key is absent, and when the
/// key already holds a tombstone.
pub fn pact_map_delete(
  core: Core,
  address: String,
  key: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  pact_map_submit(core, address, fn(kernel) {
    pact_map_kernel.delete(kernel, key, core.last_seen_sequence_number)
  })
}

fn pact_map_submit(
  core: Core,
  address: String,
  produce: fn(pact_map_kernel.PactMapState) ->
    Result(pact_map_kernel.PactMapOperation, pact_map_kernel.ProposeError),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_pact_map(core, address) {
    Error(core_error) -> Error(core_error)
    // A detached PactMap has no sequencer to settle a pending value, so a set
    // cannot be submitted yet; it is a no-operation until the channel is
    // attached.
    Ok(Detached(_)) -> Ok(#(core, [], []))
    Ok(Attached(kernel)) ->
      case produce(kernel) {
        // A refusal changes nothing, and the caller can retry later.
        Error(_) -> Ok(#(core, [], []))
        Ok(operation) ->
          stamp_attached(
            core,
            address,
            channel.PactMapState(kernel),
            [],
            channel.PactMapOperation(operation),
            channel.NoMeta,
          )
      }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// FifoWorkQueue edits
// ─────────────────────────────────────────────────────────────────────────────

/// Append `value` to the queue at `address`. An attached channel is not
/// optimistic, and the value takes effect when the operation sequences, through
/// the ack of that operation. A detached channel applies the value immediately,
/// and its attach carries the add.
pub fn fifo_work_queue_add(
  core: Core,
  address: String,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_fifo_work_queue(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events) = fifo_work_queue_kernel.add_detached(kernel, value)
      Ok(
        #(
          put_detached_channel(
            core,
            address,
            channel.FifoWorkQueueState(kernel),
          ),
          tag_fifo_work_queue_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let operation = fifo_work_queue_kernel.add(kernel, value)
      stamp_attached(
        core,
        address,
        channel.FifoWorkQueueState(kernel),
        [],
        channel.FifoWorkQueueOperation(operation),
        channel.NoMeta,
      )
    }
  }
}

/// Acquire the head of the queue at `address`, under the `acquire_id` value that
/// the caller supplies. Create that id in the runtime layer, with
/// `id.uuid_v4`. An attached channel is not optimistic. The kernel removes the
/// item when the operation sequences, and the `Acquired` event delivers it. The
/// `acquire_id` value is the key of the later `complete` or `release` call. A
/// detached channel acquires the item immediately.
/// An occupied `acquire_id` changes no state and emits no `Acquired` event.
/// The outcome is `AcquireIdInUse`, not `QueueEmpty`.
pub fn fifo_work_queue_acquire(
  core: Core,
  address: String,
  acquire_id: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  fifo_work_queue_acquire_submit(core, address, acquire_id)
  |> result.map(fn(submitted) { #(submitted.0, submitted.1, submitted.2) })
}

/// The same as `fifo_work_queue_acquire`, and the function also reports the immediate
/// outcome. The result is `Some` for a detached channel, where the acquire took
/// effect in this call. The result is `None` for an attached channel. There the
/// outcome arrives as an `AcquireResolved` resolution when the operation
/// sequences, keyed by `acquire_id`.
pub fn fifo_work_queue_acquire_submit(
  core: Core,
  address: String,
  acquire_id: String,
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(wire.OutboundOperation),
    Option(fifo_work_queue_kernel.AcquireOutcome),
  ),
  CoreError,
) {
  case locate_fifo_work_queue(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, outcome) =
        fifo_work_queue_kernel.acquire_detached(kernel, acquire_id)
      Ok(#(
        put_detached_channel(core, address, channel.FifoWorkQueueState(kernel)),
        tag_fifo_work_queue_events(address, events),
        [],
        Some(outcome),
      ))
    }
    Ok(Attached(kernel)) -> {
      let operation = fifo_work_queue_kernel.acquire(acquire_id)
      use #(core, events, outbound) <- result.try(stamp_attached(
        core,
        address,
        channel.FifoWorkQueueState(kernel),
        [],
        channel.FifoWorkQueueOperation(operation),
        channel.NoMeta,
      ))
      Ok(#(core, events, outbound, None))
    }
  }
}

/// Complete the held job `acquire_id` in the queue at `address`, which removes
/// it. The function does nothing on a detached channel, because there is nothing
/// to complete without a sequencer.
pub fn fifo_work_queue_complete(
  core: Core,
  address: String,
  acquire_id: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  fifo_work_queue_submit(
    core,
    address,
    fifo_work_queue_kernel.complete(acquire_id),
  )
}

/// Release the held job `acquire_id` in the queue at `address` back to the end
/// of that queue. The function does nothing on a detached channel.
pub fn fifo_work_queue_release(
  core: Core,
  address: String,
  acquire_id: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  fifo_work_queue_submit(
    core,
    address,
    fifo_work_queue_kernel.release(acquire_id),
  )
}

fn fifo_work_queue_submit(
  core: Core,
  address: String,
  operation: fifo_work_queue_kernel.FifoWorkQueueOperation,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_fifo_work_queue(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(_)) -> Ok(#(core, [], []))
    Ok(Attached(kernel)) ->
      stamp_attached(
        core,
        address,
        channel.FifoWorkQueueState(kernel),
        [],
        channel.FifoWorkQueueOperation(operation),
        channel.NoMeta,
      )
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// SharedDirectory edits
// ─────────────────────────────────────────────────────────────────────────────

/// Set `key` to `value` in the directory at `path`. The write is optimistic. The
/// local value appears immediately, and the operation sequences and receives an
/// ack, the same as any other operation.
pub fn directory_set(
  core: Core,
  address: String,
  path: String,
  key: String,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  directory_storage_edit(core, address, Some(value), fn(kernel) {
    directory_kernel.set(kernel, path, key, value)
  })
}

pub fn directory_delete(
  core: Core,
  address: String,
  path: String,
  key: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  directory_storage_edit(core, address, None, fn(kernel) {
    directory_kernel.delete(kernel, path, key)
  })
}

pub fn directory_clear(
  core: Core,
  address: String,
  path: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  directory_storage_edit(core, address, None, fn(kernel) {
    directory_kernel.clear(kernel, path)
  })
}

pub fn directory_create_subdirectory(
  core: Core,
  address: String,
  path: String,
  name: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  let self = client_id_to_int(core.client_id)
  directory_subdirectory_edit(core, address, fn(kernel) {
    directory_kernel.create_subdirectory(kernel, path, name, self)
  })
}

pub fn directory_delete_subdirectory(
  core: Core,
  address: String,
  path: String,
  name: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  directory_subdirectory_edit(core, address, fn(kernel) {
    directory_kernel.delete_subdirectory(kernel, path, name)
  })
}

/// A storage operation, which is a `set`, a `delete`, or a `clear`, always
/// produces an outbound operation on an attached channel. The kernel returns
/// the state, the events, the operation, and the message id.
fn directory_storage_edit(
  core: Core,
  address: String,
  dependency_value: Option(Json),
  run: fn(directory_kernel.DirectoryState) ->
    Result(
      #(
        directory_kernel.DirectoryState,
        List(directory_kernel.DirectoryEvent),
        directory_kernel.DirectoryOperation,
        Int,
      ),
      directory_kernel.KernelError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_directory(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case run(kernel) {
        Ok(#(kernel, events, _operation, _message_id)) ->
          Ok(
            #(
              put_detached_channel(
                core,
                address,
                channel.DirectoryState(kernel),
              ),
              tag_directory_events(address, events),
              [],
            ),
          )
        Error(error) ->
          Error(DirectoryOperationFailed(address, directory_detail(error)))
      }
    Ok(Attached(kernel)) -> {
      case run(kernel) {
        Ok(#(kernel, events, operation, message_id)) -> {
          use #(core, attach_outbound) <- result.try(case dependency_value {
            Some(value) -> attach_dependencies(core, address, value)
            None -> Ok(#(core, []))
          })
          use #(core, events, outbound) <- result.try(stamp_attached(
            core,
            address,
            channel.DirectoryState(kernel),
            tag_directory_events(address, events),
            channel.DirectoryOperation(operation, message_id),
            channel.DirectoryMeta(message_id),
          ))
          Ok(#(core, events, list.append(attach_outbound, outbound)))
        }
        Error(error) ->
          Error(DirectoryOperationFailed(address, directory_detail(error)))
      }
    }
  }
}

/// A subdirectory operation, which is a `create` or a `delete`, can produce no
/// outbound operation. A duplicate create, and a delete of a child that the
/// optimistic view does not contain, both update the local state and emit
/// events, and they send nothing.
fn directory_subdirectory_edit(
  core: Core,
  address: String,
  run: fn(directory_kernel.DirectoryState) ->
    Result(
      #(
        directory_kernel.DirectoryState,
        List(directory_kernel.DirectoryEvent),
        Option(directory_kernel.DirectoryOperation),
        Int,
      ),
      directory_kernel.KernelError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_directory(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case run(kernel) {
        Ok(#(kernel, events, _operation, _message_id)) ->
          Ok(
            #(
              put_detached_channel(
                core,
                address,
                channel.DirectoryState(kernel),
              ),
              tag_directory_events(address, events),
              [],
            ),
          )
        Error(error) ->
          Error(DirectoryOperationFailed(address, directory_detail(error)))
      }
    Ok(Attached(kernel)) ->
      case run(kernel) {
        Ok(#(kernel, events, Some(operation), message_id)) ->
          stamp_attached(
            core,
            address,
            channel.DirectoryState(kernel),
            tag_directory_events(address, events),
            channel.DirectoryOperation(operation, message_id),
            channel.DirectoryMeta(message_id),
          )
        Ok(#(kernel, events, None, _message_id)) ->
          Ok(
            #(
              put_attached_channel(
                core,
                address,
                channel.DirectoryState(kernel),
              ),
              tag_directory_events(address, events),
              [],
            ),
          )
        Error(error) ->
          Error(DirectoryOperationFailed(address, directory_detail(error)))
      }
  }
}

fn directory_detail(error: directory_kernel.KernelError) -> String {
  case error {
    directory_kernel.PathNotFound(path) -> "path not found: " <> path
    directory_kernel.InvalidName(name) -> "invalid subdirectory name: " <> name
    directory_kernel.UnexpectedAck(_, detail) -> detail
    directory_kernel.UnexpectedRollback(_, detail) -> detail
    directory_kernel.InvariantViolation(detail) -> detail
  }
}

/// Submit a json0 operation that the client wrote against the current
/// optimistic view of the channel. The one-operation-in-flight kernel sends the
/// operation immediately when no operation is in flight. If one is in flight,
/// the kernel composes the new operation into the buffer and releases it on the
/// next ack, in `collect_released_operations`. One operation is thus on the
/// wire at a time, at most.
pub fn submit_json_ot(
  core: Core,
  address: String,
  components: json_ot.Operation,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_json_ot(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case
        json_ot_kernel.submit(
          kernel,
          components,
          core.last_seen_sequence_number,
        )
      {
        Ok(#(kernel, _wire, events)) ->
          Ok(
            #(
              put_detached_channel(core, address, channel.JsonOtState(kernel)),
              tag_json_ot_events(address, events),
              [],
            ),
          )
        Error(error) -> Error(AckMismatch(json_ot_kernel_error_detail(error)))
      }
    Ok(Attached(kernel)) ->
      case
        json_ot_kernel.submit(
          kernel,
          components,
          core.last_seen_sequence_number,
        )
      {
        Ok(#(kernel, Some(wire), events)) ->
          stamp_attached(
            core,
            address,
            channel.JsonOtState(kernel),
            tag_json_ot_events(address, events),
            channel.JsonOtOperation(wire),
            channel.NoMeta,
          )
        Ok(#(kernel, None, events)) ->
          Ok(
            #(
              put_attached_channel(core, address, channel.JsonOtState(kernel)),
              tag_json_ot_events(address, events),
              [],
            ),
          )
        Error(error) -> Error(AckMismatch(json_ot_kernel_error_detail(error)))
      }
  }
}

/// The current optimistic json0 document of the channel. The result is `Error(Nil)`
/// when the address does not name a json0 channel, and when the core cannot
/// compute the view.
pub fn json_ot_view(
  core: Core,
  address: String,
) -> Result(json_ot.JsonValue, Nil) {
  case find_channel(core, address) {
    Ok(channel.JsonOtState(kernel)) ->
      json_ot_kernel.view(kernel) |> result.replace_error(Nil)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// Submit a rich-text delta that the client wrote against the current optimistic
/// document of the channel. The behaviour is the same as for json0. The kernel
/// sends one delta immediately, and it buffers each later delta until
/// `collect_released_operations` takes the promoted outbound operation of the
/// kernel.
pub fn submit_rich_text_ot(
  core: Core,
  address: String,
  delta: rich_text_ot.Delta,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_rich_text_ot(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case
        rich_text_ot_kernel.submit(
          kernel,
          delta,
          core.last_seen_sequence_number,
        )
      {
        Ok(#(kernel, _wire, events)) ->
          Ok(
            #(
              put_detached_channel(
                core,
                address,
                channel.RichTextOtState(kernel),
              ),
              tag_rich_text_ot_events(address, events),
              [],
            ),
          )
        Error(error) ->
          Error(AckMismatch(rich_text_ot_kernel_error_detail(error)))
      }
    Ok(Attached(kernel)) ->
      case
        rich_text_ot_kernel.submit(
          kernel,
          delta,
          core.last_seen_sequence_number,
        )
      {
        Ok(#(kernel, Some(wire), events)) ->
          stamp_attached(
            core,
            address,
            channel.RichTextOtState(kernel),
            tag_rich_text_ot_events(address, events),
            channel.RichTextOtOperation(wire),
            channel.NoMeta,
          )
        Ok(#(kernel, None, events)) ->
          Ok(
            #(
              put_attached_channel(
                core,
                address,
                channel.RichTextOtState(kernel),
              ),
              tag_rich_text_ot_events(address, events),
              [],
            ),
          )
        Error(error) ->
          Error(AckMismatch(rich_text_ot_kernel_error_detail(error)))
      }
  }
}

/// The current optimistic rich-text document of the channel. The result is
/// `Error(Nil)` when the address does not name a rich-text channel, and when the core
/// cannot compute the view.
pub fn rich_text_ot_view(
  core: Core,
  address: String,
) -> Result(rich_text_ot.Document, Nil) {
  case find_channel(core, address) {
    Ok(channel.RichTextOtState(kernel)) ->
      rich_text_ot_kernel.view(kernel) |> result.replace_error(Nil)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn json_ot_kernel_error_detail(error: json_ot_kernel.KernelError) -> String {
  case error {
    json_ot_kernel.UnexpectedAck(detail) -> detail
    json_ot_kernel.UnsupportedWindow(detail) -> detail
    json_ot_kernel.UnsupportedHistory(name) ->
      "unsupported JSON OT history: "
      <> name
      <> "; preserve the history and request owner-approved recovery"
    json_ot_kernel.OtFailure(ot) ->
      case ot {
        json_ot.BadPath(detail) -> "json0 bad path: " <> detail
        json_ot.BadValue(detail) -> "json0 bad value: " <> detail
        json_ot.UnknownSubtype(name) -> "json0 unknown subtype: " <> name
        json_ot.UnsupportedInstruction(name) ->
          "json0 unsupported instruction: " <> name
        json_ot.MalformedComponent(detail) ->
          "json0 malformed component: " <> detail
      }
  }
}

fn rich_text_ot_kernel_error_detail(
  error: rich_text_ot_kernel.KernelError,
) -> String {
  case error {
    rich_text_ot_kernel.UnexpectedAck(detail) -> detail
    rich_text_ot_kernel.UnsupportedWindow(detail) -> detail
    rich_text_ot_kernel.RichTextOtFailure(algebra) ->
      case algebra {
        rich_text_ot.Malformed(component, reason) ->
          "RichTextOt malformed " <> component <> ": " <> reason
        rich_text_ot.InvalidApply(reason) ->
          "RichTextOt invalid apply: " <> reason
        rich_text_ot.InvalidBoundary(offset) ->
          "RichTextOt invalid boundary at offset " <> int.to_string(offset)
      }
  }
}

pub fn or_map_increment(
  core: Core,
  address: String,
  key: String,
  amount: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_or_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case or_map_kernel.increment(kernel, key, amount) {
        Ok(#(kernel, events, _operation, _message_id)) ->
          Ok(
            #(
              put_detached_channel(core, address, channel.OrMapState(kernel)),
              tag_or_map_events(address, events),
              [],
            ),
          )
        Error(error) -> Error(or_map_kernel_error(address, error))
      }
    Ok(Attached(kernel)) ->
      case or_map_kernel.increment(kernel, key, amount) {
        Ok(#(kernel, events, operation, message_id)) ->
          stamp_attached(
            core,
            address,
            channel.OrMapState(kernel),
            tag_or_map_events(address, events),
            channel.OrMapOperation(operation),
            channel.OrMapMeta(message_id),
          )
        Error(error) -> Error(or_map_kernel_error(address, error))
      }
  }
}

pub fn or_map_set(
  core: Core,
  address: String,
  key: String,
  value: String,
  timestamp: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_or_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case or_map_kernel.set_register(kernel, key, value, timestamp) {
        Ok(#(kernel, events, _operation, _message_id)) ->
          Ok(
            #(
              put_detached_channel(core, address, channel.OrMapState(kernel)),
              tag_or_map_events(address, events),
              [],
            ),
          )
        Error(error) -> Error(or_map_kernel_error(address, error))
      }
    Ok(Attached(_)) -> {
      use #(core, attach_outbound) <- result.try(
        attach_dependencies_from_register_string(core, address, value),
      )
      // Re-read the channel. Attaching the dependencies of the value rewrites
      // `core.channels`, so the kernel found above is stale.
      use located <- result.try(locate_or_map(core, address))
      let kernel = case located {
        Detached(kernel) | Attached(kernel) -> kernel
      }
      case or_map_kernel.set_register(kernel, key, value, timestamp) {
        Ok(#(kernel, events, operation, message_id)) -> {
          use #(core, events, outbound) <- result.try(stamp_attached(
            core,
            address,
            channel.OrMapState(kernel),
            tag_or_map_events(address, events),
            channel.OrMapOperation(operation),
            channel.OrMapMeta(message_id),
          ))
          Ok(#(core, events, list.append(attach_outbound, outbound)))
        }
        Error(error) -> Error(or_map_kernel_error(address, error))
      }
    }
  }
}

pub fn or_map_add_member(
  core: Core,
  address: String,
  key: String,
  member: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  edit_or_map(core, address, or_map_kernel.add_member(_, key, member))
}

pub fn or_map_remove_member(
  core: Core,
  address: String,
  key: String,
  member: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  edit_or_map(core, address, or_map_kernel.remove_member(_, key, member))
}

pub fn or_map_set_mv_register(
  core: Core,
  address: String,
  key: String,
  value: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  edit_or_map(core, address, or_map_kernel.set_mv_register(_, key, value))
}

fn edit_or_map(
  core: Core,
  address: String,
  edit: fn(or_map_kernel.OrMapState) ->
    Result(
      #(
        or_map_kernel.OrMapState,
        List(or_map_kernel.OrMapEvent),
        or_map_kernel.OrMapOperation,
        Int,
      ),
      or_map_kernel.KernelError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use located <- result.try(locate_or_map(core, address))
  let kernel = case located {
    Detached(kernel) | Attached(kernel) -> kernel
  }
  use #(kernel, events, operation, message_id) <- result.try(
    edit(kernel) |> result.map_error(or_map_kernel_error(address, _)),
  )
  let state = channel.OrMapState(kernel)
  let events = tag_or_map_events(address, events)
  case located {
    Detached(_) -> Ok(#(put_detached_channel(core, address, state), events, []))
    Attached(_) ->
      stamp_attached(
        core,
        address,
        state,
        events,
        channel.OrMapOperation(operation),
        channel.OrMapMeta(message_id),
      )
  }
}

pub fn or_map_remove(
  core: Core,
  address: String,
  key: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_or_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case or_map_kernel.remove(kernel, key) {
        Ok(#(kernel, events, _operation, _message_id)) ->
          Ok(
            #(
              put_detached_channel(core, address, channel.OrMapState(kernel)),
              tag_or_map_events(address, events),
              [],
            ),
          )
        Error(error) -> Error(or_map_kernel_error(address, error))
      }

    Ok(Attached(kernel)) ->
      case or_map_kernel.remove(kernel, key) {
        Ok(#(kernel, events, operation, message_id)) ->
          stamp_attached(
            core,
            address,
            channel.OrMapState(kernel),
            tag_or_map_events(address, events),
            channel.OrMapOperation(operation),
            channel.OrMapMeta(message_id),
          )
        Error(error) -> Error(or_map_kernel_error(address, error))
      }
  }
}

/// Convert an error of the or-map kernel into a `CoreError` value. A mode
/// mismatch is incorrect use of the API. Set-state and clock failures retain
/// the channel address. Legacy errors retain their existing mapping.
fn or_map_kernel_error(
  address: String,
  error: or_map_kernel.KernelError,
) -> CoreError {
  case error {
    or_map_kernel.ModeMismatch(detail) -> OrMapModeMismatch(address, detail)
    or_map_kernel.InvalidSetState(detail)
    | or_map_kernel.CounterExhausted(detail) ->
      OrMapOperationFailed(address, detail)
    or_map_kernel.UnexpectedAck(detail)
    | or_map_kernel.UnexpectedRollback(detail)
    | or_map_kernel.CorruptDelta(detail)
    | or_map_kernel.NegativeTally(detail) -> AckMismatch(detail)
  }
}

pub fn or_set_add(
  core: Core,
  address: String,
  element: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_or_set(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        or_set_kernel.add(kernel, element)
      Ok(
        #(
          put_detached_channel(core, address, channel.OrSetState(kernel)),
          tag_or_set_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        or_set_kernel.add(kernel, element)
      stamp_attached(
        core,
        address,
        channel.OrSetState(kernel),
        tag_or_set_events(address, events),
        channel.OrSetOperation(operation),
        channel.OrSetMeta(message_id),
      )
    }
  }
}

pub fn or_set_remove(
  core: Core,
  address: String,
  element: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_or_set(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        or_set_kernel.remove(kernel, element)
      Ok(
        #(
          put_detached_channel(core, address, channel.OrSetState(kernel)),
          tag_or_set_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        or_set_kernel.remove(kernel, element)
      stamp_attached(
        core,
        address,
        channel.OrSetState(kernel),
        tag_or_set_events(address, events),
        channel.OrSetOperation(operation),
        channel.OrSetMeta(message_id),
      )
    }
  }
}

fn mutate_sequence_crdt(
  core: Core,
  address: String,
  dependencies: Option(Json),
  mutate: fn(sequence_crdt_kernel.SequenceCrdtState) ->
    Result(
      #(
        sequence_crdt_kernel.SequenceCrdtState,
        List(sequence_crdt_kernel.SequenceCrdtEvent),
        sequence_crdt_kernel.SequenceCrdtOperation,
        Int,
      ),
      sequence_crdt_kernel.EditError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_sequence_crdt(core, address) {
    Error(error) -> Error(error)
    Ok(Detached(kernel)) ->
      case mutate(kernel) {
        Error(error) ->
          Error(SequenceCrdtOperationFailed(
            address,
            sequence_crdt_kernel.edit_error_detail(error),
          ))
        Ok(#(kernel, events, _operation, _message_id)) ->
          Ok(
            #(
              put_detached_channel(
                core,
                address,
                channel.SequenceCrdtState(kernel),
              ),
              tag_sequence_crdt_events(address, events),
              [],
            ),
          )
      }
    Ok(Attached(kernel)) ->
      case mutate(kernel) {
        Error(error) ->
          Error(SequenceCrdtOperationFailed(
            address,
            sequence_crdt_kernel.edit_error_detail(error),
          ))
        Ok(#(kernel, events, operation, message_id)) -> {
          use #(core, attach_outbound) <- result.try(case dependencies {
            Some(value) -> attach_dependencies(core, address, value)
            None -> Ok(#(core, []))
          })
          use #(core, events, outbound) <- result.try(stamp_attached(
            core,
            address,
            channel.SequenceCrdtState(kernel),
            tag_sequence_crdt_events(address, events),
            channel.SequenceCrdtOperation(operation),
            channel.SequenceCrdtMeta(message_id),
          ))
          Ok(#(core, events, list.append(attach_outbound, outbound)))
        }
      }
  }
}

pub fn sequence_crdt_insert(
  core: Core,
  address: String,
  index: Int,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_sequence_crdt(core, address, Some(value), sequence_crdt_kernel.insert(
    _,
    index,
    value,
  ))
}

pub fn sequence_crdt_delete(
  core: Core,
  address: String,
  index: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_sequence_crdt(core, address, None, sequence_crdt_kernel.delete(
    _,
    index,
  ))
}

pub fn sequence_crdt_move(
  core: Core,
  address: String,
  from_index: Int,
  to_index: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_sequence_crdt(core, address, None, sequence_crdt_kernel.move(
    _,
    from_index,
    to_index,
  ))
}

pub fn sequence_crdt_replace(
  core: Core,
  address: String,
  index: Int,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_sequence_crdt(core, address, Some(value), sequence_crdt_kernel.replace(
    _,
    index,
    value,
  ))
}

/// A text mutation returns an `Option(text_crdt_kernel.Submission)` value, and it
/// does not always produce an operation. A valid empty edit changes nothing.
/// See the module docs of `text_crdt_kernel`. A `Some` result updates the state,
/// emits the events, and, on an attached channel, stamps and submits one
/// channel operation. A `None` result changes no state and no submission
/// counter of the runtime, and it produces no event and no outbound operation.
fn mutate_text_crdt(
  core: Core,
  address: String,
  mutate: fn(text_crdt_kernel.TextCrdtState) ->
    Result(
      #(
        text_crdt_kernel.TextCrdtState,
        List(text_crdt_kernel.TextCrdtEvent),
        Option(text_crdt_kernel.Submission),
      ),
      text_crdt_kernel.EditError,
    ),
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_text_crdt(core, address) {
    Error(error) -> Error(error)
    Ok(Detached(kernel)) ->
      case mutate(kernel) {
        Error(error) ->
          Error(TextCrdtOperationFailed(
            address,
            text_crdt_kernel.edit_error_detail(error),
          ))
        Ok(#(kernel, events, _submission)) ->
          Ok(
            #(
              put_detached_channel(core, address, channel.TextCrdtState(kernel)),
              tag_text_crdt_events(address, events),
              [],
            ),
          )
      }
    Ok(Attached(kernel)) ->
      case mutate(kernel) {
        Error(error) ->
          Error(TextCrdtOperationFailed(
            address,
            text_crdt_kernel.edit_error_detail(error),
          ))
        Ok(#(
          kernel,
          events,
          Some(text_crdt_kernel.Submission(operation, message_id)),
        )) ->
          stamp_attached(
            core,
            address,
            channel.TextCrdtState(kernel),
            tag_text_crdt_events(address, events),
            channel.TextCrdtOperation(operation),
            channel.TextCrdtMeta(message_id),
          )
        Ok(#(kernel, events, None)) ->
          Ok(
            #(
              put_attached_channel(core, address, channel.TextCrdtState(kernel)),
              tag_text_crdt_events(address, events),
              [],
            ),
          )
      }
  }
}

pub fn text_crdt_insert(
  core: Core,
  address: String,
  index: Int,
  value: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_text_crdt(core, address, text_crdt_kernel.insert(_, index, value))
}

pub fn text_crdt_delete_range(
  core: Core,
  address: String,
  start: Int,
  end: Int,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_text_crdt(core, address, text_crdt_kernel.delete_range(_, start, end))
}

pub fn text_crdt_replace_range(
  core: Core,
  address: String,
  start: Int,
  end: Int,
  value: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_text_crdt(core, address, text_crdt_kernel.replace_range(
    _,
    start,
    end,
    value,
  ))
}

pub fn text_crdt_append(
  core: Core,
  address: String,
  value: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  mutate_text_crdt(core, address, fn(kernel) {
    Ok(text_crdt_kernel.append(kernel, value))
  })
}

pub fn g_set_add(
  core: Core,
  address: String,
  element: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_g_set(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        g_set_kernel.add(kernel, element)
      Ok(
        #(
          put_detached_channel(core, address, channel.GSetState(kernel)),
          tag_g_set_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        g_set_kernel.add(kernel, element)
      stamp_attached(
        core,
        address,
        channel.GSetState(kernel),
        tag_g_set_events(address, events),
        channel.GSetOperation(operation),
        channel.GSetMeta(message_id),
      )
    }
  }
}

pub fn two_p_set_add(
  core: Core,
  address: String,
  element: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_two_p_set(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        two_p_set_kernel.add(kernel, element)
      Ok(
        #(
          put_detached_channel(core, address, channel.TwoPSetState(kernel)),
          tag_two_p_set_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        two_p_set_kernel.add(kernel, element)
      stamp_attached(
        core,
        address,
        channel.TwoPSetState(kernel),
        tag_two_p_set_events(address, events),
        channel.TwoPSetOperation(operation),
        channel.TwoPSetMeta(message_id),
      )
    }
  }
}

pub fn two_p_set_remove(
  core: Core,
  address: String,
  element: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_two_p_set(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, _operation, _message_id) =
        two_p_set_kernel.remove(kernel, element)
      Ok(
        #(
          put_detached_channel(core, address, channel.TwoPSetState(kernel)),
          tag_two_p_set_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let #(kernel, events, operation, message_id) =
        two_p_set_kernel.remove(kernel, element)
      stamp_attached(
        core,
        address,
        channel.TwoPSetState(kernel),
        tag_two_p_set_events(address, events),
        channel.TwoPSetOperation(operation),
        channel.TwoPSetMeta(message_id),
      )
    }
  }
}

pub fn register_map_write(
  core: Core,
  address: String,
  key: String,
  value: Json,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_register_map(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events) =
        register_map_kernel.write_detached(kernel, key, value)
      Ok(
        #(
          put_detached_channel(core, address, channel.RegisterMapState(kernel)),
          tag_register_map_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(_)) -> {
      // Attaching the dependencies of the value rewrites `core.channels`, so
      // the kernel found above is stale. Read it again.
      use #(core, attach_outbound) <- result.try(attach_dependencies(
        core,
        address,
        value,
      ))
      use located <- result.try(locate_register_map(core, address))
      let kernel = case located {
        Detached(kernel) | Attached(kernel) -> kernel
      }
      let operation =
        register_map_kernel.write(
          kernel,
          key,
          value,
          core.last_seen_sequence_number,
        )
      use #(core, events, outbound) <- result.try(stamp_attached(
        core,
        address,
        channel.RegisterMapState(kernel),
        [],
        channel.RegisterMapOperation(operation),
        channel.NoMeta,
      ))
      Ok(#(core, events, list.append(attach_outbound, outbound)))
    }
  }
}

pub type ClaimSubmitResult {
  ClaimPending(
    core: Core,
    outbound: List(wire.OutboundOperation),
    immediate_outcome: Option(claims_kernel.ClaimOutcome),
  )
  ClaimAlreadyClaimed(current_value: Json)
  ClaimAlreadyPendingLocally
}

pub fn claim_once(
  core: Core,
  address: String,
  key: String,
  value: Json,
) -> Result(ClaimSubmitResult, CoreError) {
  case locate_claims(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) ->
      case claims_kernel.get(kernel, key) {
        Ok(current_value) -> Ok(ClaimAlreadyClaimed(current_value))
        Error(Nil) -> {
          let kernel = claims_kernel.set_detached(kernel, key, value)
          let core =
            put_detached_channel(core, address, channel.ClaimsState(kernel))
          Ok(ClaimPending(
            core: core,
            outbound: [],
            immediate_outcome: Some(claims_kernel.Accepted(value)),
          ))
        }
      }
    Ok(Attached(kernel)) ->
      case
        claims_kernel.claim_once(
          kernel,
          key,
          value,
          core.last_seen_sequence_number,
        )
      {
        Ok(claims_kernel.AlreadyClaimed(current_value)) ->
          Ok(ClaimAlreadyClaimed(current_value))
        Ok(claims_kernel.Submitted(kernel, operation)) -> {
          use #(core, attach_outbound) <- result.try(attach_dependencies(
            core,
            address,
            value,
          ))
          use #(core, _events, outbound) <- result.try(stamp_attached(
            core,
            address,
            channel.ClaimsState(kernel),
            [],
            channel.ClaimsOperation(operation),
            channel.NoMeta,
          ))
          Ok(ClaimPending(
            core: core,
            outbound: list.append(attach_outbound, outbound),
            immediate_outcome: None,
          ))
        }
        Error(claims_kernel.AlreadyPendingLocally(_)) ->
          Ok(ClaimAlreadyPendingLocally)
        Error(claims_kernel.UnexpectedAck(_, detail))
        | Error(claims_kernel.UnexpectedRollback(_, detail)) ->
          Error(AckMismatch(detail))
      }
  }
}

pub fn compare_and_set_claim(
  core: Core,
  address: String,
  key: String,
  value: Json,
) -> Result(ClaimSubmitResult, CoreError) {
  case locate_claims(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let kernel = claims_kernel.set_detached(kernel, key, value)
      let core =
        put_detached_channel(core, address, channel.ClaimsState(kernel))
      Ok(ClaimPending(
        core: core,
        outbound: [],
        immediate_outcome: Some(claims_kernel.Accepted(value)),
      ))
    }
    Ok(Attached(kernel)) ->
      case
        claims_kernel.compare_and_set_claim(
          kernel,
          key,
          value,
          core.last_seen_sequence_number,
        )
      {
        Ok(claims_kernel.Submitted(kernel, operation)) -> {
          use #(core, attach_outbound) <- result.try(attach_dependencies(
            core,
            address,
            value,
          ))
          use #(core, _events, outbound) <- result.try(stamp_attached(
            core,
            address,
            channel.ClaimsState(kernel),
            [],
            channel.ClaimsOperation(operation),
            channel.NoMeta,
          ))
          Ok(ClaimPending(
            core: core,
            outbound: list.append(attach_outbound, outbound),
            immediate_outcome: None,
          ))
        }
        Ok(claims_kernel.AlreadyClaimed(current_value)) ->
          Ok(ClaimAlreadyClaimed(current_value))
        Error(claims_kernel.AlreadyPendingLocally(_)) ->
          Ok(ClaimAlreadyPendingLocally)
        Error(claims_kernel.UnexpectedAck(_, detail))
        | Error(claims_kernel.UnexpectedRollback(_, detail)) ->
          Error(AckMismatch(detail))
      }
  }
}

pub fn task_manager_volunteer(
  core: Core,
  address: String,
  task_id: String,
) -> Result(
  #(
    Core,
    List(#(String, ChannelEvent)),
    List(wire.OutboundOperation),
    task_manager_kernel.VolunteerOutcome,
  ),
  CoreError,
) {
  case locate_task_manager(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events, outcome) =
        task_manager_kernel.volunteer_detached(
          kernel,
          task_id,
          client_id_to_int(core.client_id),
        )
      Ok(#(
        put_detached_channel(core, address, channel.TaskManagerState(kernel)),
        tag_task_manager_events(address, events),
        [],
        outcome,
      ))
    }
    Ok(Attached(kernel)) -> {
      let message_id = core.next_client_sequence_number
      let #(kernel, operation, outcome) =
        task_manager_kernel.volunteer(
          kernel,
          task_id,
          client_id_to_int(core.client_id),
          message_id,
        )
      case operation {
        None ->
          Ok(#(
            put_attached_channel(
              core,
              address,
              channel.TaskManagerState(kernel),
            ),
            [],
            [],
            outcome,
          ))
        Some(operation) -> {
          use #(core, events, outbound) <- result.try(stamp_attached(
            core,
            address,
            channel.TaskManagerState(kernel),
            [],
            channel.TaskManagerOperation(operation),
            channel.TaskManagerMeta(message_id),
          ))
          Ok(#(core, events, outbound, outcome))
        }
      }
    }
  }
}

pub fn task_manager_abandon(
  core: Core,
  address: String,
  task_id: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_task_manager(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      let #(kernel, events) =
        task_manager_kernel.abandon_detached(
          kernel,
          task_id,
          client_id_to_int(core.client_id),
        )
      Ok(
        #(
          put_detached_channel(core, address, channel.TaskManagerState(kernel)),
          tag_task_manager_events(address, events),
          [],
        ),
      )
    }
    Ok(Attached(kernel)) -> {
      let message_id = core.next_client_sequence_number
      let #(kernel, operation, events) =
        task_manager_kernel.abandon(
          kernel,
          task_id,
          client_id_to_int(core.client_id),
          message_id,
        )
      case operation {
        None ->
          Ok(
            #(
              put_attached_channel(
                core,
                address,
                channel.TaskManagerState(kernel),
              ),
              tag_task_manager_events(address, events),
              [],
            ),
          )
        Some(operation) ->
          stamp_attached(
            core,
            address,
            channel.TaskManagerState(kernel),
            tag_task_manager_events(address, events),
            channel.TaskManagerOperation(operation),
            channel.TaskManagerMeta(message_id),
          )
      }
    }
  }
}

pub fn task_manager_complete(
  core: Core,
  address: String,
  task_id: String,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case locate_task_manager(core, address) {
    Error(core_error) -> Error(core_error)
    Ok(Detached(kernel)) -> {
      case
        task_manager_kernel.assigned(
          kernel,
          task_id,
          client_id_to_int(core.client_id),
          True,
        )
      {
        False -> Error(TaskNotAssigned(address, task_id))
        True -> {
          let #(kernel, events) =
            task_manager_kernel.complete_detached(kernel, task_id)
          Ok(
            #(
              put_detached_channel(
                core,
                address,
                channel.TaskManagerState(kernel),
              ),
              tag_task_manager_events(address, events),
              [],
            ),
          )
        }
      }
    }
    Ok(Attached(kernel)) -> {
      let message_id = core.next_client_sequence_number
      case
        task_manager_kernel.complete(
          kernel,
          task_id,
          client_id_to_int(core.client_id),
          message_id,
        )
      {
        Ok(#(kernel, operation)) ->
          stamp_attached(
            core,
            address,
            channel.TaskManagerState(kernel),
            [],
            channel.TaskManagerOperation(operation),
            channel.TaskManagerMeta(message_id),
          )
        Error(task_manager_kernel.NotAssigned(_)) ->
          Error(TaskNotAssigned(address, task_id))
        Error(task_manager_kernel.UnexpectedAck(_, detail))
        | Error(task_manager_kernel.UnexpectedRollback(_, detail))
        | Error(task_manager_kernel.UnexpectedResubmit(_, detail)) ->
          Error(AckMismatch(detail))
      }
    }
  }
}

/// The position of the target channel of an edit. This type holds the kernel
/// after the type check.
type Located(kernel) {
  Detached(kernel)
  Attached(kernel)
}

fn locate_map(
  core: Core,
  address: String,
) -> Result(Located(map_kernel.MapState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.MapState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.MapState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.MapChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_counter(
  core: Core,
  address: String,
) -> Result(Located(counter_kernel.CounterState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.CounterState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.CounterState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.CounterChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_pn_counter(
  core: Core,
  address: String,
) -> Result(Located(pn_counter_kernel.PnCounterState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.PnCounterState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.PnCounterState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.PnCounterChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_g_counter(
  core: Core,
  address: String,
) -> Result(Located(g_counter_kernel.GCounterState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.GCounterState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.GCounterState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.GCounterChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_pact_map(
  core: Core,
  address: String,
) -> Result(Located(pact_map_kernel.PactMapState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.PactMapState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.PactMapState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.PactMapChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_fifo_work_queue(
  core: Core,
  address: String,
) -> Result(Located(fifo_work_queue_kernel.FifoWorkQueueState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.FifoWorkQueueState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.FifoWorkQueueState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.FifoWorkQueueChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_or_map(
  core: Core,
  address: String,
) -> Result(Located(or_map_kernel.OrMapState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.OrMapState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.OrMapState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.OrMapChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_or_set(
  core: Core,
  address: String,
) -> Result(Located(or_set_kernel.OrSetState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.OrSetState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.OrSetState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.OrSetChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_sequence_crdt(
  core: Core,
  address: String,
) -> Result(Located(sequence_crdt_kernel.SequenceCrdtState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.SequenceCrdtState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.SequenceCrdtState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.SequenceCrdtChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_text_crdt(
  core: Core,
  address: String,
) -> Result(Located(text_crdt_kernel.TextCrdtState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.TextCrdtState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.TextCrdtState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.TextCrdtChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_g_set(
  core: Core,
  address: String,
) -> Result(Located(g_set_kernel.GSetState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.GSetState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.GSetState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.GSetChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_two_p_set(
  core: Core,
  address: String,
) -> Result(Located(two_p_set_kernel.TwoPSetState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.TwoPSetState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.TwoPSetState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.TwoPSetChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_register_map(
  core: Core,
  address: String,
) -> Result(Located(register_map_kernel.RegisterMapState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.RegisterMapState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.RegisterMapState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.RegisterMapChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_claims(
  core: Core,
  address: String,
) -> Result(Located(claims_kernel.ClaimsState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.ClaimsState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.ClaimsState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.ClaimsChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_task_manager(
  core: Core,
  address: String,
) -> Result(Located(task_manager_kernel.TaskManagerState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.TaskManagerState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.TaskManagerState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.TaskManagerChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_json_ot(
  core: Core,
  address: String,
) -> Result(Located(json_ot_kernel.JsonOtState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.JsonOtState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.JsonOtState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.JsonOtChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_rich_text_ot(
  core: Core,
  address: String,
) -> Result(Located(rich_text_ot_kernel.RichTextOtState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.RichTextOtState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.RichTextOtState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.RichTextOtChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_directory(
  core: Core,
  address: String,
) -> Result(Located(directory_kernel.DirectoryState), CoreError) {
  use located <- result.try(locate_channel(core, address))
  case located {
    Detached(channel.DirectoryState(kernel)) -> Ok(Detached(kernel))
    Attached(channel.DirectoryState(kernel)) -> Ok(Attached(kernel))
    Detached(other) | Attached(other) ->
      Error(WrongChannelType(
        address,
        expected: channel.DirectoryChannel,
        actual: channel.channel_type(other),
      ))
  }
}

fn locate_channel(
  core: Core,
  address: String,
) -> Result(Located(ChannelState), CoreError) {
  case dict.get(core.detached, address) {
    Ok(state) -> Ok(Detached(state))
    Error(_) ->
      case dict.get(core.channels, address) {
        Ok(state) -> Ok(Attached(state))
        Error(_) ->
          Error(UnknownChannel(address, core.last_seen_sequence_number))
      }
  }
}

/// Check that `address` resolves to the channel type that the caller
/// requested.
pub fn require_channel_type(
  core: Core,
  address: String,
  expected: channel.ChannelType,
) -> Result(Nil, CoreError) {
  use located <- result.try(locate_channel(core, address))
  let state = case located {
    Detached(state) | Attached(state) -> state
  }
  let actual = channel.channel_type(state)
  case actual == expected {
    True -> Ok(Nil)
    False -> Error(WrongChannelType(address, expected, actual))
  }
}

fn attach_dependencies(
  core: Core,
  source_address: String,
  value: Json,
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  use context <- result.try(handle_context(source_address))
  use addresses <- result.try(
    handle.collect_routed_addresses(value, context)
    |> result.map_error(fn(error) {
      ContainerOperationFailed(fluid_container.InvalidRoute(
        "handle",
        string.inspect(error),
      ))
    }),
  )
  use references <- result.try(
    list.try_map(addresses, fn(address) {
      handle.reference_from_path("/" <> address)
      |> result.map_error(fn(error) {
        ContainerOperationFailed(fluid_container.InvalidRoute(
          "handle",
          string.inspect(error),
        ))
      })
    }),
  )
  use #(core, _) <- result.try(prepare_attachments(
    core,
    source_address,
    references,
  ))
  Ok(#(core, []))
}

fn handle_context(address: String) -> Result(String, CoreError) {
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  Ok("/" <> fluid_summary.encode_component(route.data_store_id))
}

fn attach_dependencies_from_register_string(
  core: Core,
  source_address: String,
  value: String,
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  case json.parse(value, wire.json_value_decoder()) {
    Ok(json_value) -> attach_dependencies(core, source_address, json_value)
    Error(_) -> Ok(#(core, []))
  }
}

pub fn prepare_attachments(
  core: Core,
  source_address: String,
  references: List(handle.Reference),
) -> Result(#(Core, List(fluid_container.MessageKind)), CoreError) {
  use source_address <- result.try(resolve_alias(core, source_address))
  use _ <- result.try(locate_channel(core, source_address))
  let core =
    Core(
      ..core,
      bindings: dict.insert(
        core.bindings,
        source_address,
        merge_references(
          dict.get(core.bindings, source_address) |> result.unwrap([]),
          references,
        ),
      ),
    )
  prepare_graph_attachments(core, references)
}

fn prepare_graph_attachments(
  core: Core,
  references: List(handle.Reference),
) -> Result(#(Core, List(fluid_container.MessageKind)), CoreError) {
  let visible_datastores = dict.keys(core.routing.datastores)
  let core = Core(..core, prepared_attachments: [])
  use candidates <- result.try(attachment_candidates(core, references))
  use #(core, messages, _) <- result.try(
    list.try_fold(references, #(core, [], []), fn(acc, reference) {
      let #(core, messages, visited) = acc
      use #(core, next, visited) <- result.try(prepare_reference(
        core,
        reference,
        visited,
        visible_datastores,
        candidates,
      ))
      Ok(#(core, list.append(messages, next), visited))
    }),
  )
  let #(core, messages) = case has_datastore_attach(messages), core.compressor {
    True, Some(compressor) -> {
      let #(compressor, range) = fluid_ids.take_creation_range(compressor)
      #(Core(..core, compressor: Some(compressor)), case range {
        Some(range) -> [fluid_container.IdAllocation(range), ..messages]
        None -> messages
      })
    }
    _, _ -> #(core, messages)
  }
  Ok(#(Core(..core, prepared_attachments: messages), messages))
}

fn prepare_reference(
  core: Core,
  reference: handle.Reference,
  visited: List(String),
  visible_datastores: List(String),
  candidates: List(String),
) -> Result(#(Core, List(fluid_container.MessageKind), List(String)), CoreError) {
  use address <- result.try(routed_reference_address(core, reference))
  case list.any(visited, fn(seen) { seen == address }) {
    True -> Ok(#(core, [], visited))
    False -> {
      let visited = [address, ..visited]
      use route <- result.try(
        fluid_container.route_from_path("/" <> address)
        |> result.map_error(ContainerOperationFailed),
      )
      use _ <- result.try(case has_channel(core, address) {
        True -> Ok(Nil)
        False -> Error(UnknownChannel(address, core.last_seen_sequence_number))
      })
      use _ <- result.try(case core.active_tree_transaction {
        Some(#(active_address, _, _, _)) if active_address == address ->
          transaction_error(address, "tree transaction blocks attachment")
        _ -> Ok(Nil)
      })
      case
        dict.get(core.local_datastores, route.data_store_id),
        dict.has_key(core.routing.datastores, route.data_store_id)
      {
        Ok(store), False ->
          prepare_local_datastore(
            Core(
              ..core,
              routing: Routing(
                ..core.routing,
                datastores: dict.insert(
                  core.routing.datastores,
                  route.data_store_id,
                  store.package_path,
                ),
              ),
            ),
            route.data_store_id,
            store,
            visited,
            visible_datastores,
            candidates,
          )
        _, _ -> {
          use #(core, messages, visited) <- result.try(prepare_bound_references(
            core,
            address,
            visited,
            visible_datastores,
            candidates,
          ))
          case dict.get(core.detached, address) {
            Error(_) -> Ok(#(core, messages, visited))
            Ok(state) ->
              case list.contains(visible_datastores, route.data_store_id) {
                False -> Ok(#(core, messages, visited))
                True -> {
                  use snapshot <- result.try(detached_attach_snapshot(
                    core,
                    address,
                    state,
                  ))
                  use kind <- result.try(detached_attachment_message(
                    core,
                    address,
                    snapshot,
                  ))
                  use attached <- result.try(promote_detached_channel(
                    core,
                    address,
                    state,
                  ))
                  Ok(#(attached, list.append(messages, [kind]), visited))
                }
              }
          }
        }
      }
    }
  }
}

fn prepare_local_datastore(
  core: Core,
  data_store_id: String,
  store: LocalDatastore,
  visited: List(String),
  visible_datastores: List(String),
  candidates: List(String),
) -> Result(#(Core, List(fluid_container.MessageKind), List(String)), CoreError) {
  let available =
    core.detached
    |> dict.to_list
    |> list.filter_map(fn(entry) {
      case fluid_container.route_from_path("/" <> entry.0) {
        Ok(route) if route.data_store_id == data_store_id ->
          Ok(#(entry.0, route.channel_id, entry.1))
        _ -> Error(Nil)
      }
    })
  use _ <- result.try(seed_requirement(
    list.any(available, fn(entry) { entry.1 == store.entry_point_channel_id }),
    "declared datastore has no entry point channel",
  ))
  let seeds =
    list.filter_map(available, fn(entry) {
      case
        entry.1 == store.entry_point_channel_id
        || list.contains(candidates, entry.0)
      {
        True -> Ok(entry.0)
        False -> Error(Nil)
      }
    })
  let channels =
    list.filter(available, fn(entry) { list.contains(seeds, entry.0) })
  use _ <- result.try(
    list.try_fold(channels, Nil, fn(_, entry) {
      case core.active_tree_transaction {
        Some(#(active_address, _, _, _)) if active_address == entry.0 ->
          transaction_error(entry.0, "tree transaction blocks attachment")
        _ -> Ok(Nil)
      }
    }),
  )
  let visited =
    list.fold(channels, visited, fn(visited, entry) {
      case list.contains(visited, entry.0) {
        True -> visited
        False -> [entry.0, ..visited]
      }
    })
  use #(core, messages, visited) <- result.try(
    list.try_fold(channels, #(core, [], visited), fn(acc, entry) {
      let #(core, messages, visited) = acc
      use #(core, next, visited) <- result.try(prepare_bound_references(
        core,
        entry.0,
        visited,
        visible_datastores,
        candidates,
      ))
      Ok(#(core, list.append(messages, next), visited))
    }),
  )
  use snapshots <- result.try(
    list.try_map(channels, fn(entry) {
      use snapshot <- result.try(detached_attach_snapshot(
        core,
        entry.0,
        entry.2,
      ))
      Ok(#(entry.1, snapshot))
    }),
  )
  use routes <- result.try(
    channels
    |> list.try_fold([], fn(routes, entry) {
      use references <- result.try(references_for(core, entry.0))
      Ok(list.append(routes, list.map(references, handle.reference_path)))
    })
    |> result.map(list.unique),
  )
  use attach <- result.try(
    case core.compressor {
      Some(compressor) ->
        wire_op.encode_datastore_attach_with_context(
          data_store_id,
          store.package_path,
          snapshots,
          routes,
          compressor,
        )
      None ->
        wire_op.encode_datastore_attach(
          data_store_id,
          store.package_path,
          snapshots,
          routes,
        )
    }
    |> result.map_error(ContainerOperationFailed),
  )
  use core <- result.try(
    list.try_fold(channels, core, fn(core, entry) {
      use attached <- result.try(promote_detached_channel(
        core,
        entry.0,
        entry.2,
      ))
      Ok(attached)
    }),
  )
  Ok(#(core, list.append(messages, [attach]), visited))
}

fn detached_attach_snapshot(
  core: Core,
  address: String,
  state: ChannelState,
) -> Result(channel.Snapshot, CoreError) {
  case state {
    channel.TreeState(tree) -> {
      use compressor <- result.try(
        core.compressor
        |> option.to_result(BadBootstrapSeed(
          "tree attach requires a document compressor",
        )),
      )
      tree_runtime.snapshot_for_attach(tree, compressor)
      |> result.map(channel.TreeSnapshot)
      |> result.map_error(fn(error) { TreeOperationFailed(address, error) })
    }
    _ ->
      channel.attach_snapshot(state)
      |> result.map_error(ChannelBoundaryFailed)
  }
}

fn detached_attachment_message(
  core: Core,
  address: String,
  snapshot: channel.Snapshot,
) -> Result(fluid_container.MessageKind, CoreError) {
  case snapshot {
    channel.TreeSnapshot(tree) -> {
      use route <- result.try(
        fluid_container.route_from_path("/" <> address)
        |> result.map_error(ContainerOperationFailed),
      )
      use compressor <- result.try(
        core.compressor
        |> option.to_result(BadBootstrapSeed(
          "tree attach requires a document compressor",
        )),
      )
      wire_op.encode_tree_attach(route, tree, compressor)
      |> result.map_error(ContainerOperationFailed)
    }
    _ ->
      wire_op.attachment_message(address, snapshot)
      |> result.map_error(ContainerOperationFailed)
  }
}

fn promote_detached_channel(
  core: Core,
  address: String,
  state: ChannelState,
) -> Result(Core, CoreError) {
  case state {
    channel.TreeState(tree) -> {
      let promoted = tree_kernel.promote_attach(tree)
      use forest <- result.try(checkout_forest(core, address))
      use forest <- result.try(
        tree_branch.update_document(forest, fn(_) { Ok(#(promoted, Nil)) })
        |> result.map(fn(value) { value.0 })
        |> result.map_error(fn(error) { TreeOperationFailed(address, error) }),
      )
      Ok(
        add_attached_channel(core, address, channel.TreeState(promoted))
        |> fn(core) {
          Core(
            ..core,
            detached: dict.delete(core.detached, address),
            tree_checkouts: dict.insert(core.tree_checkouts, address, forest),
          )
        },
      )
    }
    _ -> {
      use attached <- result.try(
        channel.attach_state(state, replica: core.client_id)
        |> result.map_error(ChannelBoundaryFailed),
      )
      Ok(
        add_attached_channel(core, address, attached)
        |> fn(core) {
          Core(..core, detached: dict.delete(core.detached, address))
        },
      )
    }
  }
}

fn prepare_bound_references(
  core: Core,
  address: String,
  visited: List(String),
  visible_datastores: List(String),
  candidates: List(String),
) -> Result(#(Core, List(fluid_container.MessageKind), List(String)), CoreError) {
  use references <- result.try(references_for(core, address))
  let core =
    Core(..core, bindings: dict.insert(core.bindings, address, references))
  list.try_fold(references, #(core, [], visited), fn(acc, reference) {
    let #(core, messages, visited) = acc
    use #(core, next, visited) <- result.try(prepare_reference(
      core,
      reference,
      visited,
      visible_datastores,
      candidates,
    ))
    Ok(#(core, list.append(messages, next), visited))
  })
}

fn attachment_candidates(
  core: Core,
  references: List(handle.Reference),
) -> Result(List(String), CoreError) {
  use pending <- result.try(
    list.try_map(references, routed_reference_address(core, _)),
  )
  attachment_candidate_closure(core, pending, [])
}

fn attachment_candidate_closure(
  core: Core,
  pending: List(String),
  included: List(String),
) -> Result(List(String), CoreError) {
  case pending {
    [] -> Ok(included)
    [address, ..rest] ->
      case list.contains(included, address) {
        True -> attachment_candidate_closure(core, rest, included)
        False -> {
          use route <- result.try(
            fluid_container.route_from_path("/" <> address)
            |> result.map_error(ContainerOperationFailed),
          )
          let entry_point = case
            dict.get(core.local_datastores, route.data_store_id),
            dict.has_key(core.routing.datastores, route.data_store_id)
          {
            Ok(store), False -> [
              route.data_store_id <> "/" <> store.entry_point_channel_id,
            ]
            _, _ -> []
          }
          use references <- result.try(references_for(core, address))
          use reached <- result.try(
            list.try_map(references, routed_reference_address(core, _)),
          )
          attachment_candidate_closure(
            core,
            list.append(rest, list.append(entry_point, reached)),
            list.append(included, [address]),
          )
        }
      }
  }
}

fn routed_reference_address(
  core: Core,
  reference: handle.Reference,
) -> Result(String, CoreError) {
  use address <- result.try(
    handle.routed_address(handle.reference_to_json(reference), "/")
    |> result.map_error(fn(error) {
      ContainerOperationFailed(fluid_container.InvalidRoute(
        "handle",
        string.inspect(error),
      ))
    }),
  )
  resolve_alias(core, address)
}

fn references_for(
  core: Core,
  address: String,
) -> Result(List(handle.Reference), CoreError) {
  let retained = dict.get(core.bindings, address) |> result.unwrap([])
  use state <- result.try(case locate_channel(core, address) {
    Ok(Detached(state)) | Ok(Attached(state)) -> Ok(state)
    Error(error) -> Error(error)
  })
  use context <- result.try(handle_context(address))
  use addresses <- result.try(
    channel.routed_handle_addresses(state, context)
    |> result.map_error(fn(error) {
      ContainerOperationFailed(fluid_container.InvalidRoute(
        "handle dependencies",
        string.inspect(error),
      ))
    }),
  )
  let current =
    list.filter_map(addresses, fn(address) {
      handle.reference_from_path("/" <> address)
    })
  Ok(merge_references(retained, current))
}

pub fn capture_bindings(
  core: Core,
  address: String,
) -> Result(Core, CoreError) {
  use references <- result.try(references_for(core, address))
  Ok(Core(..core, bindings: dict.insert(core.bindings, address, references)))
}

fn merge_references(
  retained: List(handle.Reference),
  added: List(handle.Reference),
) -> List(handle.Reference) {
  list.fold(added, retained, fn(references, reference) {
    case
      list.any(references, fn(existing) {
        handle.reference_path(existing) == handle.reference_path(reference)
      })
    {
      True -> references
      False -> list.append(references, [reference])
    }
  })
}

fn has_datastore_attach(messages: List(fluid_container.MessageKind)) -> Bool {
  list.any(messages, fn(message) {
    case message {
      fluid_container.DatastoreAttach(..) -> True
      _ -> False
    }
  })
}

fn has_tree_attach(messages: List(fluid_container.MessageKind)) -> Bool {
  list.any(messages, fn(message) {
    case message {
      fluid_container.ChannelAttach(
        _,
        "https://graph.microsoft.com/types/tree",
        _,
      ) -> True
      _ -> False
    }
  })
}

fn stamp_attached(
  core: Core,
  address: String,
  state: ChannelState,
  events: List(#(String, ChannelEvent)),
  operation: channel.ChannelOperation,
  meta: channel.LocalOperationMeta,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  case core.prepared_attachments {
    [] ->
      stamp_attached_operation(core, address, state, events, operation, meta)
    prepared -> {
      let datastore_attach = has_datastore_attach(prepared)
      case datastore_attach || has_tree_attach(prepared) {
        True -> {
          let #(core, prepared) = case datastore_attach, core.compressor {
            False, Some(compressor) -> {
              let #(compressor, range) =
                fluid_ids.take_creation_range(compressor)
              #(Core(..core, compressor: Some(compressor)), case range {
                Some(range) -> [fluid_container.IdAllocation(range), ..prepared]
                None -> prepared
              })
            }
            _, _ -> #(core, prepared)
          }
          stamp_attachment_batch(
            core,
            prepared,
            address,
            state,
            events,
            operation,
            meta,
          )
        }
        False -> {
          use #(core, attachments) <- result.try(
            stamp_prepared_channel_attaches(
              Core(..core, prepared_attachments: []),
              prepared,
            ),
          )
          use #(core, events, outbound) <- result.try(stamp_attached_operation(
            core,
            address,
            state,
            events,
            operation,
            meta,
          ))
          Ok(#(core, events, list.append(attachments, outbound)))
        }
      }
    }
  }
}

fn stamp_attached_operation(
  core: Core,
  address: String,
  state: ChannelState,
  events: List(#(String, ChannelEvent)),
  operation: channel.ChannelOperation,
  meta: channel.LocalOperationMeta,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  let client_sequence_number = core.next_client_sequence_number
  use outbound <- result.try(
    wire_op.outbound_channel_operation(
      address: address,
      client_sequence_number: client_sequence_number,
      reference_sequence_number: core.last_seen_sequence_number,
      operation: operation,
    )
    |> result.map_error(ContainerOperationFailed),
  )
  use pending <- result.try(pending_submission(
    core.client_id,
    client_sequence_number,
    core.last_seen_sequence_number,
    InFlightOperation(
      core.client_id,
      client_sequence_number,
      address,
      operation,
      meta,
    ),
    outbound,
  ))
  let core =
    Core(
      ..core,
      channels: dict.insert(core.channels, address, state),
      next_client_sequence_number: client_sequence_number + 1,
      in_flight: list.append(core.in_flight, [
        pending,
      ]),
    )
  Ok(#(core, events, [outbound]))
}

fn stamp_prepared_channel_attaches(
  core: Core,
  messages: List(fluid_container.MessageKind),
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  case core.compressor {
    Some(compressor) -> {
      let #(compressor, range) = fluid_ids.take_creation_range(compressor)
      case range {
        Some(range) ->
          stamp_allocated_channel_attaches(
            Core(..core, compressor: Some(compressor)),
            [fluid_container.IdAllocation(range), ..messages],
          )
        None -> stamp_channel_attaches(core, messages)
      }
    }
    None -> stamp_channel_attaches(core, messages)
  }
}

fn stamp_channel_attaches(
  core: Core,
  messages: List(fluid_container.MessageKind),
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  list.try_fold(messages, #(core, []), fn(acc, message) {
    let #(core, outbound) = acc
    case message {
      fluid_container.ChannelAttach(route, type_name, snapshot) -> {
        use address <- result.try(
          fluid_container.route_key(route)
          |> result.map_error(ContainerOperationFailed),
        )
        use decoded <- result.try(decode_prepared_attach(
          core,
          route,
          type_name,
          snapshot,
        ))
        let csn = core.next_client_sequence_number
        use contents <- result.try(
          fluid_container.encode(message)
          |> result.map_error(ContainerOperationFailed),
        )
        let sent =
          wire.OutboundOperation(
            csn,
            core.last_seen_sequence_number,
            "op",
            contents,
            None,
          )
        use pending <- result.try(pending_submission(
          core.client_id,
          csn,
          core.last_seen_sequence_number,
          InFlightAttach(core.client_id, csn, address, decoded),
          sent,
        ))
        Ok(#(
          Core(
            ..core,
            next_client_sequence_number: csn + 1,
            in_flight: list.append(core.in_flight, [pending]),
          ),
          list.append(outbound, [sent]),
        ))
      }
      _ ->
        Error(AckMismatch(
          "non-channel message was prepared outside a datastore batch",
        ))
    }
  })
}

fn stamp_allocated_channel_attaches(
  core: Core,
  messages: List(fluid_container.MessageKind),
) -> Result(#(Core, List(wire.OutboundOperation)), CoreError) {
  let csn = core.next_client_sequence_number
  let metadata =
    Some(json.object([#("groupedOpCount", json.int(list.length(messages)))]))
  let last = list.length(messages) - 1
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      True,
      metadata,
      list.index_map(messages, fn(kind, index) {
        fluid_container.ContainerMessage(kind, index, case index {
          0 -> Some(json.object([#("batch", json.bool(True))]))
          index if index == last ->
            Some(json.object([#("batch", json.bool(False))]))
          _ -> None
        })
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let outbound =
    wire.OutboundOperation(
      csn,
      core.last_seen_sequence_number,
      "op",
      contents,
      metadata,
    )
  use pending <- result.try(
    list.try_map(messages, pending_tree_batch_item(core, csn, _)),
  )
  Ok(
    #(
      Core(
        ..core,
        next_client_sequence_number: csn + 1,
        in_flight: list.append(core.in_flight, [
          InFlightBatch(
            core.client_id,
            csn,
            core.last_seen_sequence_number,
            True,
            None,
            messages,
            pending,
          ),
        ]),
      ),
      [outbound],
    ),
  )
}

fn decode_prepared_attach(
  core: Core,
  route: fluid_container.Route,
  type_name: String,
  snapshot: Json,
) -> Result(channel.Snapshot, CoreError) {
  case type_name {
    "https://graph.microsoft.com/types/tree" -> {
      use compressor <- result.try(
        core.compressor
        |> option.to_result(BadBootstrapSeed(
          "tree attach requires a document compressor",
        )),
      )
      use view_id <- result.try(attachment_view_id(core, route))
      wire_op.decode_attach_snapshot_with_context(
        type_name,
        snapshot,
        compressor,
        view_id,
        "/" <> fluid_summary.encode_component(route.data_store_id),
        core.last_seen_sequence_number,
        core.minimum_sequence_number,
      )
      |> result.map_error(ContainerOperationFailed)
    }
    _ ->
      wire_op.decode_attach_snapshot(type_name, snapshot)
      |> result.map_error(ContainerOperationFailed)
  }
}

fn stamp_attachment_batch(
  core: Core,
  prepared: List(fluid_container.MessageKind),
  address: String,
  state: ChannelState,
  events: List(#(String, ChannelEvent)),
  operation: channel.ChannelOperation,
  meta: channel.LocalOperationMeta,
) -> Result(
  #(Core, List(#(String, ChannelEvent)), List(wire.OutboundOperation)),
  CoreError,
) {
  use route <- result.try(
    fluid_container.route_from_path("/" <> address)
    |> result.map_error(ContainerOperationFailed),
  )
  use encoded_operation <- result.try(
    wire_op.encode_channel_operation(operation)
    |> result.map_error(ChannelBoundaryFailed),
  )
  let kinds =
    list.append(prepared, [
      fluid_container.ChannelOperation(route, encoded_operation),
    ])
  let csn = core.next_client_sequence_number
  let batch_id = case prepared {
    [
      fluid_container.IdAllocation(fluid_ids.CreationRange(
        ids: Some(fluid_ids.RangeIds(local_id_ranges: [_, ..], ..)),
        ..,
      )),
      ..
    ] -> Some(core.client_id <> "_[" <> int.to_string(csn) <> "]")
    _ -> None
  }
  let metadata =
    Some(
      json.object(case batch_id {
        Some(batch_id) -> [
          #("batchId", json.string(batch_id)),
          #("groupedOpCount", json.int(list.length(kinds))),
        ]
        None -> [#("groupedOpCount", json.int(list.length(kinds)))]
      }),
    )
  let last = list.length(kinds) - 1
  use contents <- result.try(
    fluid_container.encode_batch(fluid_container.DecodedBatch(
      True,
      metadata,
      list.index_map(kinds, fn(kind, index) {
        let boundary = case index {
          0 ->
            Some(
              json.object(case batch_id {
                Some(batch_id) -> [
                  #("batch", json.bool(True)),
                  #("batchId", json.string(batch_id)),
                ]
                None -> [#("batch", json.bool(True))]
              }),
            )
          index if index == last ->
            Some(json.object([#("batch", json.bool(False))]))
          _ -> None
        }
        fluid_container.ContainerMessage(kind, index, boundary)
      }),
    ))
    |> result.map_error(ContainerOperationFailed),
  )
  let outbound =
    wire.OutboundOperation(
      csn,
      core.last_seen_sequence_number,
      "op",
      contents,
      metadata,
    )
  use placeholders <- result.try(
    list.try_map(prepared, pending_tree_batch_item(core, csn, _)),
  )
  let pending =
    InFlightBatch(
      core.client_id,
      csn,
      core.last_seen_sequence_number,
      True,
      batch_id,
      kinds,
      list.append(placeholders, [
        InFlightOperation(core.client_id, csn, address, operation, meta),
      ]),
    )
  Ok(
    #(
      Core(
        ..core,
        channels: dict.insert(core.channels, address, state),
        prepared_attachments: [],
        next_client_sequence_number: csn + 1,
        in_flight: list.append(core.in_flight, [pending]),
      ),
      events,
      [outbound],
    ),
  )
}

fn tag_events(
  address: String,
  events: List(ChannelEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, event) })
}

fn tag_resolution(
  address: String,
  resolution: Option(Resolution),
) -> List(#(String, Resolution)) {
  case resolution {
    Some(resolution) -> [#(address, resolution)]
    None -> []
  }
}

fn tag_map_events(
  address: String,
  events: List(map_kernel.MapEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.MapEvent(event)) })
}

fn tag_counter_events(
  address: String,
  events: List(counter_kernel.CounterEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.CounterEvent(event)) })
}

fn tag_pn_counter_events(
  address: String,
  events: List(pn_counter_kernel.PnCounterEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.PnCounterEvent(event)) })
}

fn tag_g_counter_events(
  address: String,
  events: List(g_counter_kernel.GCounterEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.GCounterEvent(event)) })
}

fn tag_json_ot_events(
  address: String,
  events: List(json_ot_kernel.JsonOtEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.JsonOtEvent(event)) })
}

fn tag_rich_text_ot_events(
  address: String,
  events: List(rich_text_ot_kernel.RichTextOtEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.RichTextOtEvent(event)) })
}

fn tag_fifo_work_queue_events(
  address: String,
  events: List(fifo_work_queue_kernel.FifoWorkQueueEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.FifoWorkQueueEvent(event)) })
}

fn tag_directory_events(
  address: String,
  events: List(directory_kernel.DirectoryEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.DirectoryEvent(event)) })
}

fn tag_or_map_events(
  address: String,
  events: List(or_map_kernel.OrMapEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.OrMapEvent(event)) })
}

fn tag_or_set_events(
  address: String,
  events: List(or_set_kernel.OrSetEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.OrSetEvent(event)) })
}

fn tag_sequence_crdt_events(
  address: String,
  events: List(sequence_crdt_kernel.SequenceCrdtEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.SequenceCrdtEvent(event)) })
}

fn tag_text_crdt_events(
  address: String,
  events: List(text_crdt_kernel.TextCrdtEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.TextCrdtEvent(event)) })
}

fn tag_g_set_events(
  address: String,
  events: List(g_set_kernel.GSetEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.GSetEvent(event)) })
}

fn tag_two_p_set_events(
  address: String,
  events: List(two_p_set_kernel.TwoPSetEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.TwoPSetEvent(event)) })
}

fn tag_register_map_events(
  address: String,
  events: List(register_map_kernel.RegisterMapEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.RegisterMapEvent(event)) })
}

fn tag_task_manager_events(
  address: String,
  events: List(task_manager_kernel.TaskManagerEvent),
) -> List(#(String, ChannelEvent)) {
  list.map(events, fn(event) { #(address, channel.TaskManagerEvent(event)) })
}

// ─────────────────────────────────────────────────────────────────────────────
// Reads
// ─────────────────────────────────────────────────────────────────────────────

pub fn get(core: Core, address: String, key: String) -> Result(Json, Nil) {
  case find_channel(core, address) {
    Ok(channel.MapState(kernel)) -> map_kernel.get(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn has(core: Core, address: String, key: String) -> Bool {
  result.is_ok(get(core, address, key))
}

pub fn size(core: Core, address: String) -> Int {
  case find_channel(core, address) {
    Ok(channel.MapState(kernel)) -> map_kernel.size(kernel)
    Ok(_) | Error(Nil) -> 0
  }
}

pub fn keys(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.MapState(kernel)) -> map_kernel.keys(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn entries(core: Core, address: String) -> List(#(String, Json)) {
  case find_channel(core, address) {
    Ok(channel.MapState(kernel)) -> map_kernel.entries(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

/// The current optimistic value of the counter. The result is `Error(Nil)` when the
/// address does not exist, and when it does not name a counter channel.
pub fn counter_value(core: Core, address: String) -> Result(Int, Nil) {
  case find_channel(core, address) {
    Ok(channel.CounterState(kernel)) -> Ok(kernel.value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The current optimistic value of the PN-counter. The result is `Error(Nil)` when the
/// address does not exist, and when it does not name a PN-counter channel.
pub fn pn_counter_value(core: Core, address: String) -> Result(Int, Nil) {
  case find_channel(core, address) {
    Ok(channel.PnCounterState(kernel)) -> Ok(pn_counter_kernel.value(kernel))
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The current optimistic value of the grow-only counter. The result is
/// `Error(Nil)` when the address does not exist, and when it does not name a
/// GCounter channel.
pub fn g_counter_value(core: Core, address: String) -> Result(Int, Nil) {
  case find_channel(core, address) {
    Ok(channel.GCounterState(kernel)) -> Ok(g_counter_kernel.value(kernel))
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The accepted value for `key` in the PactMap at `address`. The result is
/// `Error(Nil)` when the key has no accepted value, because it is still pending or it
/// is absent, and when the address does not name a PactMap channel.
pub fn pact_map_get(
  core: Core,
  address: String,
  key: String,
) -> Result(Json, Nil) {
  case find_channel(core, address) {
    Ok(channel.PactMapState(kernel)) -> pact_map_kernel.get(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The accepted entry for `key`, which is the value with its sequence number.
/// The result is `Error(Nil)` when the key is absent.
pub fn pact_map_get_with_details(
  core: Core,
  address: String,
  key: String,
) -> Result(pact_map_kernel.Accepted, Nil) {
  case find_channel(core, address) {
    Ok(channel.PactMapState(kernel)) ->
      pact_map_kernel.get_with_details(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The pending proposal for `key`, which is its value with the signoff list that
/// it still waits on. The result is `Error(Nil)` when nothing is pending, and when the
/// address does not name a PactMap.
///
/// The kernel freezes the signoff list from the connected roster when the `Set`
/// operation sequences. That list thus names the room at that moment, and not
/// the room now.
pub fn pact_map_pending(
  core: Core,
  address: String,
  key: String,
) -> Result(pact_map_kernel.Pending, Nil) {
  case find_channel(core, address) {
    Ok(channel.PactMapState(kernel)) -> pact_map_kernel.pending(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// Whether `key` has a pending value now, which a client proposed and no room
/// has accepted yet.
pub fn pact_map_is_pending(core: Core, address: String, key: String) -> Bool {
  case find_channel(core, address) {
    Ok(channel.PactMapState(kernel)) -> pact_map_kernel.is_pending(kernel, key)
    Ok(_) | Error(Nil) -> False
  }
}

/// Every key with an accepted pact or a pending pact, sorted.
pub fn pact_map_keys(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.PactMapState(kernel)) -> pact_map_kernel.keys(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

/// The number of items that wait in the queue at `address`. The count does not
/// include an acquired job. The result is `Error(Nil)` when the address does not
/// exist, and when it does not name a FIFO work queue.
pub fn fifo_work_queue_size(core: Core, address: String) -> Result(Int, Nil) {
  case find_channel(core, address) {
    Ok(channel.FifoWorkQueueState(kernel)) ->
      Ok(fifo_work_queue_kernel.size(kernel))
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The values in the queue at `address`, which no client acquired yet, front
/// first.
pub fn fifo_work_queue_items(core: Core, address: String) -> List(Json) {
  case find_channel(core, address) {
    Ok(channel.FifoWorkQueueState(kernel)) ->
      fifo_work_queue_kernel.summary_queue(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

/// The jobs that clients hold at `address` now, keyed by acquire id and sorted
/// by that id.
pub fn fifo_work_queue_jobs(
  core: Core,
  address: String,
) -> List(#(String, fifo_work_queue_kernel.JobEntry)) {
  case find_channel(core, address) {
    Ok(channel.FifoWorkQueueState(kernel)) ->
      fifo_work_queue_kernel.summary_jobs(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn or_map_value(
  core: Core,
  address: String,
  key: String,
) -> Result(or_map_kernel.OrMapValue, Nil) {
  case find_channel(core, address) {
    Ok(channel.OrMapState(kernel)) -> or_map_kernel.get(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn or_map_values(
  core: Core,
  address: String,
  key: String,
) -> Result(List(String), Nil) {
  case or_map_value(core, address, key) {
    Ok(or_map_kernel.MvRegister(values)) -> Ok(values)
    Ok(or_map_kernel.Tally(_))
    | Ok(or_map_kernel.Register(_))
    | Ok(or_map_kernel.SetMembers(_))
    | Error(Nil) -> Error(Nil)
  }
}

pub fn or_map_keys(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.OrMapState(kernel)) -> or_map_kernel.keys(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn or_map_entries(
  core: Core,
  address: String,
) -> List(#(String, or_map_kernel.OrMapValue)) {
  case find_channel(core, address) {
    Ok(channel.OrMapState(kernel)) -> or_map_kernel.entries(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn or_set_contains(core: Core, address: String, element: String) -> Bool {
  case find_channel(core, address) {
    Ok(channel.OrSetState(kernel)) -> or_set_kernel.contains(kernel, element)
    Ok(_) | Error(Nil) -> False
  }
}

pub fn or_set_values(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.OrSetState(kernel)) -> or_set_kernel.values(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn sequence_crdt_values(core: Core, address: String) -> List(Json) {
  case find_channel(core, address) {
    Ok(channel.SequenceCrdtState(kernel)) -> sequence_crdt_kernel.values(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn sequence_crdt_length(core: Core, address: String) -> Int {
  case find_channel(core, address) {
    Ok(channel.SequenceCrdtState(kernel)) -> sequence_crdt_kernel.length(kernel)
    Ok(_) | Error(Nil) -> 0
  }
}

/// The current visible optimistic string of the text channel. The result is `""`
/// when the address does not exist, and when it does not name a text
/// channel.
pub fn text_crdt_value(core: Core, address: String) -> String {
  case find_channel(core, address) {
    Ok(channel.TextCrdtState(kernel)) -> text_crdt_kernel.value(kernel)
    Ok(_) | Error(Nil) -> ""
  }
}

/// The current optimistic grapheme count of the text channel. The result is `0`
/// when the address does not exist, and when it does not name a text
/// channel.
pub fn text_crdt_length(core: Core, address: String) -> Int {
  case find_channel(core, address) {
    Ok(channel.TextCrdtState(kernel)) -> text_crdt_kernel.length(kernel)
    Ok(_) | Error(Nil) -> 0
  }
}

/// The graphemes in `[start, end)` of the optimistic string of the text channel.
/// The result is an error string when the range `start..end` is invalid, when
/// the address does not exist, and when the address does not name a text
/// channel.
pub fn text_crdt_substring(
  core: Core,
  address: String,
  start: Int,
  end: Int,
) -> Result(String, String) {
  case find_channel(core, address) {
    Ok(channel.TextCrdtState(kernel)) ->
      case text_crdt_kernel.substring(kernel, start, end) {
        Ok(value) -> Ok(value)
        Error(error) -> Error(text_crdt_kernel.edit_error_detail(error))
      }
    Ok(_) | Error(Nil) ->
      Error(
        "text_crdt_substring requires a TextCrdt channel at "
        <> address
        <> ", found none",
      )
  }
}

/// Capture the immutable optimistic text for later anchor creation.
pub fn text_crdt_snapshot(
  core: Core,
  address: String,
) -> Result(text_crdt_kernel.TextCrdtSnapshot, String) {
  case find_channel(core, address) {
    Ok(channel.TextCrdtState(kernel)) -> Ok(text_crdt_kernel.snapshot(kernel))
    Ok(_) | Error(Nil) ->
      Error("text_crdt_snapshot requires a TextCrdt channel at " <> address)
  }
}

/// Create a stable anchor at the gap at `index`. `bias` selects the adjacent
/// grapheme that the anchor binds to. `Before` binds it to the grapheme after
/// the gap, and `After` binds it to the grapheme before the gap. See
/// `text_crdt_kernel.Bias`. The result is an error string when the index is out of
/// bounds, when the address does not exist, and when the address does not name a
/// text channel.
pub fn text_crdt_anchor_at(
  core: Core,
  address: String,
  index: Int,
  bias: text_crdt_kernel.Bias,
) -> Result(text_crdt_kernel.TextCrdtAnchor, String) {
  case find_channel(core, address) {
    Ok(channel.TextCrdtState(kernel)) ->
      case text_crdt_kernel.anchor_at(kernel, index, bias) {
        Ok(anchor) -> Ok(anchor)
        Error(error) -> Error(text_crdt_kernel.anchor_error_detail(error))
      }
    Ok(_) | Error(Nil) ->
      Error(
        "text_crdt_anchor_at requires a TextCrdt channel at "
        <> address
        <> ", found none",
      )
  }
}

/// Resolve an anchor to a current optimistic grapheme index. The result is an
/// error string when the anchor target is stale or unknown, when the address
/// does not exist, and when the address does not name a text channel.
pub fn text_crdt_resolve_anchor(
  core: Core,
  address: String,
  anchor: text_crdt_kernel.TextCrdtAnchor,
) -> Result(Int, String) {
  case find_channel(core, address) {
    Ok(channel.TextCrdtState(kernel)) ->
      case text_crdt_kernel.resolve_anchor(kernel, anchor) {
        Ok(index) -> Ok(index)
        Error(error) -> Error(text_crdt_kernel.anchor_error_detail(error))
      }
    Ok(_) | Error(Nil) ->
      Error(
        "text_crdt_resolve_anchor requires a TextCrdt channel at "
        <> address
        <> ", found none",
      )
  }
}

/// An anchor at the start of the text. It always resolves to 0. The function is
/// pure. It needs no `Core` value and no address, because the anchor carries no
/// document state.
pub fn text_crdt_start_anchor() -> text_crdt_kernel.TextCrdtAnchor {
  text_crdt_kernel.start_anchor()
}

/// An anchor at the end of the text. It always resolves to the current grapheme
/// count, and it moves as the text becomes longer. The function is pure, the
/// same as `text_crdt_start_anchor`.
pub fn text_crdt_end_anchor() -> text_crdt_kernel.TextCrdtAnchor {
  text_crdt_kernel.end_anchor()
}

/// Encode an anchor as a self-describing JSON value, for example to send it
/// through presence for a shared cursor.
pub fn text_crdt_anchor_to_json(
  anchor: text_crdt_kernel.TextCrdtAnchor,
) -> Json {
  text_crdt_kernel.anchor_to_json(anchor)
}

/// Decode an anchor from a JSON string that `text_crdt_anchor_to_json` produced. The
/// result is an error string for malformed JSON.
pub fn text_crdt_anchor_from_json(
  json_string: String,
) -> Result(text_crdt_kernel.TextCrdtAnchor, String) {
  case text_crdt_kernel.anchor_from_json(json_string) {
    Ok(anchor) -> Ok(anchor)
    Error(error) ->
      Error("invalid anchor JSON: " <> format_json_decode_error(error))
  }
}

/// Format a `json.DecodeError` value as a string for a person to read. The
/// function follows the variant pattern of `roost/frame.gleam`.
fn format_json_decode_error(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of input"
    json.UnexpectedByte(byte) -> "unexpected byte: " <> byte
    json.UnexpectedSequence(bytes) -> "unexpected sequence: " <> bytes
    json.UnableToDecode(errors) ->
      "unable to decode: "
      <> string.join(
        list.map(errors, fn(e) {
          "expected "
          <> e.expected
          <> ", found "
          <> e.found
          <> case e.path {
            [] -> ""
            path -> " at " <> string.join(path, ".")
          }
        }),
        "; ",
      )
  }
}

pub fn g_set_contains(core: Core, address: String, element: String) -> Bool {
  case find_channel(core, address) {
    Ok(channel.GSetState(kernel)) -> g_set_kernel.contains(kernel, element)
    Ok(_) | Error(Nil) -> False
  }
}

pub fn g_set_values(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.GSetState(kernel)) -> g_set_kernel.values(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn two_p_set_contains(
  core: Core,
  address: String,
  element: String,
) -> Bool {
  case find_channel(core, address) {
    Ok(channel.TwoPSetState(kernel)) ->
      two_p_set_kernel.contains(kernel, element)
    Ok(_) | Error(Nil) -> False
  }
}

pub fn two_p_set_values(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.TwoPSetState(kernel)) -> two_p_set_kernel.values(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

/// An optimistic read of a directory key at `path`, with the pending edits
/// applied.
pub fn directory_get(
  core: Core,
  address: String,
  path: String,
  key: String,
) -> Result(Json, Nil) {
  case find_channel(core, address) {
    Ok(channel.DirectoryState(kernel)) ->
      directory_kernel.get(kernel, path, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The optimistic `#(key, value)` entries of the directory at `path`, in
/// order.
pub fn directory_entries(
  core: Core,
  address: String,
  path: String,
) -> List(#(String, Json)) {
  case find_channel(core, address) {
    Ok(channel.DirectoryState(kernel)) -> directory_kernel.entries(kernel, path)
    Ok(_) | Error(Nil) -> []
  }
}

/// The names of the optimistic child directories of the directory at `path`, in
/// order.
pub fn directory_subdirectories(
  core: Core,
  address: String,
  path: String,
) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.DirectoryState(kernel)) ->
      directory_kernel.subdirectories(kernel, path)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn directory_has_subdirectory(
  core: Core,
  address: String,
  path: String,
  name: String,
) -> Bool {
  case find_channel(core, address) {
    Ok(channel.DirectoryState(kernel)) ->
      directory_kernel.has_subdirectory(kernel, path, name)
    Ok(_) | Error(Nil) -> False
  }
}

pub fn register_map_read(
  core: Core,
  address: String,
  key: String,
  policy: register_map_kernel.ReadPolicy,
) -> Result(Json, Nil) {
  case find_channel(core, address) {
    Ok(channel.RegisterMapState(kernel)) ->
      register_map_kernel.read(kernel, key, policy)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn register_map_versions(
  core: Core,
  address: String,
  key: String,
) -> Result(List(Json), Nil) {
  case find_channel(core, address) {
    Ok(channel.RegisterMapState(kernel)) ->
      register_map_kernel.read_versions(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn register_map_keys(core: Core, address: String) -> List(String) {
  case find_channel(core, address) {
    Ok(channel.RegisterMapState(kernel)) -> register_map_kernel.keys(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

pub fn get_claim(
  core: Core,
  address: String,
  key: String,
) -> Result(Json, Nil) {
  case find_channel(core, address) {
    Ok(channel.ClaimsState(kernel)) -> claims_kernel.get(kernel, key)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn has_claim(core: Core, address: String, key: String) -> Bool {
  case find_channel(core, address) {
    Ok(channel.ClaimsState(kernel)) -> claims_kernel.has(kernel, key)
    Ok(_) | Error(Nil) -> False
  }
}

pub fn task_manager_assigned(
  core: Core,
  address: String,
  task_id: String,
) -> Bool {
  case find_channel(core, address) {
    Ok(channel.TaskManagerState(kernel)) ->
      task_manager_kernel.assigned(
        kernel,
        task_id,
        client_id_to_int(core.client_id),
        True,
      )
    Ok(_) | Error(Nil) -> False
  }
}

pub fn task_manager_queued(
  core: Core,
  address: String,
  task_id: String,
) -> Bool {
  case find_channel(core, address) {
    Ok(channel.TaskManagerState(kernel)) ->
      task_manager_kernel.queued(
        kernel,
        task_id,
        client_id_to_int(core.client_id),
        True,
      )
    Ok(_) | Error(Nil) -> False
  }
}

pub fn task_manager_queues(
  core: Core,
  address: String,
) -> List(#(String, List(Int))) {
  case find_channel(core, address) {
    Ok(channel.TaskManagerState(kernel)) ->
      task_manager_kernel.summary_queues(kernel)
    Ok(_) | Error(Nil) -> []
  }
}

fn find_channel(core: Core, address: String) -> Result(ChannelState, Nil) {
  dict.get(core.channels, address)
  |> result.lazy_or(fn() { dict.get(core.detached, address) })
}

fn put_attached_channel(
  core: Core,
  address: String,
  state: ChannelState,
) -> Core {
  Core(..core, channels: dict.insert(core.channels, address, state))
}

fn put_tree_channel(
  core: Core,
  address: String,
  state: tree_kernel.TreeState,
) -> Core {
  case dict.has_key(core.detached, address) {
    True -> put_detached_channel(core, address, channel.TreeState(state))
    False -> put_attached_channel(core, address, channel.TreeState(state))
  }
}

fn put_detached_channel(
  core: Core,
  address: String,
  state: ChannelState,
) -> Core {
  Core(..core, detached: dict.insert(core.detached, address, state))
}

fn add_attached_channel(
  core: Core,
  address: String,
  state: ChannelState,
) -> Core {
  Core(
    ..core,
    routing: register_channel_attributes(
      core.routing,
      address,
      channel.channel_type(state),
    ),
    channels: dict.insert(core.channels, address, state),
    channel_order: list.unique(list.append(core.channel_order, [address])),
  )
}

fn register_channel_attributes(
  routing: Routing,
  address: String,
  kind: channel.ChannelType,
) -> Routing {
  Routing(
    ..routing,
    channel_attributes: dict.insert(
      routing.channel_attributes,
      address,
      channel.fluid_attributes(kind),
    ),
  )
}

fn client_id_to_int(client_id: String) -> Int {
  client_id.to_int(client_id)
}
