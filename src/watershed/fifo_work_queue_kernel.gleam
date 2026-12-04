//// Pure port of FluidFramework's ConsensusOrderedCollection queue semantics.
////
//// The collection is not optimistic. An attached add, acquire, complete, or
//// release changes the committed state only when its operation sequences.
////
//// An acquire moves an item from the FIFO queue into job tracking. A complete
//// or a release accepts a missing entry, because a sequenced leave can already
//// have released that job.
////
//// An acquire with an occupied id changes no state and emits no event. The
//// local requester receives `AcquireIdInUse`. Job summaries, disconnect
//// notifications, and client removal use UTF-8 byte order for acquire ids.

import gleam/dict.{type Dict}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import watershed/canonical_json

pub type FifoWorkQueueState {
  FifoWorkQueueState(
    /// FIFO queue. The head is the front, which is the next item to remove.
    queue: List(Json),
    /// acquireId to held item. The owner is the client id that acquired the
    /// item, or `None` for a local acquisition on an unattached collection.
    jobs: Dict(String, JobEntry),
  )
}

pub type JobEntry {
  JobEntry(value: Json, owner: Option(Int))
}

pub type FifoWorkQueueOperation {
  Add(value: Json)
  Acquire(acquire_id: String)
  Complete(acquire_id: String)
  Release(acquire_id: String)
}

pub type FifoWorkQueueEvent {
  /// `newly_added` separates a new add from a release that returns an item to
  /// the queue.
  Added(value: Json, newly_added: Bool, local: Bool)
  Acquired(value: Json, owner: Option(Int), local: Bool)
  Completed(value: Json, local: Bool)
  /// A notification only. The kernel releases a locally held item when the
  /// leave sequences. This event changes no state.
  LocalReleased(value: Json, intentional: Bool)
}

pub type AcquireOutcome {
  AcquiredItem(acquire_id: String, value: Json)
  QueueEmpty
  /// The acquire id already holds an item. The held item and queue do not change.
  AcquireIdInUse(acquire_id: String)
  /// The kernel never produces this event. The runtime resolves an acquire
  /// that is still pending with `Aborted` when the document closes before the
  /// operation sequences.
  Aborted
}

pub fn new() -> FifoWorkQueueState {
  FifoWorkQueueState(queue: [], jobs: dict.new())
}

pub fn from_summary(
  queue: List(Json),
  jobs: List(#(String, JobEntry)),
) -> FifoWorkQueueState {
  FifoWorkQueueState(queue: queue, jobs: jobs_to_dict(jobs))
}

pub fn summary_queue(state: FifoWorkQueueState) -> List(Json) {
  state.queue
}

pub fn summary_jobs(state: FifoWorkQueueState) -> List(#(String, JobEntry)) {
  sorted_jobs(state)
}

pub fn size(state: FifoWorkQueueState) -> Int {
  list.length(state.queue)
}

pub fn add(_state: FifoWorkQueueState, value: Json) -> FifoWorkQueueOperation {
  Add(value)
}

pub fn acquire(acquire_id: String) -> FifoWorkQueueOperation {
  Acquire(acquire_id)
}

pub fn complete(acquire_id: String) -> FifoWorkQueueOperation {
  Complete(acquire_id)
}

pub fn release(acquire_id: String) -> FifoWorkQueueOperation {
  Release(acquire_id)
}

pub fn add_detached(
  state: FifoWorkQueueState,
  value: Json,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  apply_add_core(state, value, True, True)
}

pub fn acquire_detached(
  state: FifoWorkQueueState,
  acquire_id: String,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent), AcquireOutcome) {
  ack_local_acquire(state, acquire_id, None)
}

pub fn apply_add(
  state: FifoWorkQueueState,
  value: Json,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  apply_add_core(state, value, True, False)
}

pub fn apply_acquire(
  state: FifoWorkQueueState,
  acquire_id: String,
  author: Option(Int),
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent), Option(Json)) {
  let #(state, events, outcome) =
    apply_acquire_core(state, acquire_id, author, False)
  let value = case outcome {
    AcquiredItem(_, value) -> Some(value)
    QueueEmpty | AcquireIdInUse(_) | Aborted -> None
  }
  #(state, events, value)
}

pub fn apply_complete(
  state: FifoWorkQueueState,
  acquire_id: String,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  apply_complete_core(state, acquire_id, False)
}

pub fn apply_release(
  state: FifoWorkQueueState,
  acquire_id: String,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  apply_release_core(state, acquire_id, False)
}

pub fn apply_remote(
  state: FifoWorkQueueState,
  operation: FifoWorkQueueOperation,
  author: Int,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  case operation {
    Add(value) -> apply_add_core(state, value, True, False)
    Acquire(acquire_id) -> {
      let #(state, events, _) =
        apply_acquire_core(state, acquire_id, Some(author), False)
      #(state, events)
    }
    Complete(acquire_id) -> apply_complete_core(state, acquire_id, False)
    Release(acquire_id) -> apply_release_core(state, acquire_id, False)
  }
}

pub fn ack_local(
  state: FifoWorkQueueState,
  operation: FifoWorkQueueOperation,
  author: Int,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent), Option(AcquireOutcome)) {
  case operation {
    Add(value) -> {
      let #(state, events) = apply_add_core(state, value, True, True)
      #(state, events, None)
    }
    Acquire(acquire_id) -> {
      let #(state, events, outcome) =
        ack_local_acquire(state, acquire_id, Some(author))
      #(state, events, Some(outcome))
    }
    Complete(acquire_id) -> {
      let #(state, events) = apply_complete_core(state, acquire_id, True)
      #(state, events, None)
    }
    Release(acquire_id) -> {
      let #(state, events) = apply_release_core(state, acquire_id, True)
      #(state, events, None)
    }
  }
}

pub fn ack_local_acquire(
  state: FifoWorkQueueState,
  acquire_id: String,
  author: Option(Int),
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent), AcquireOutcome) {
  apply_acquire_core(state, acquire_id, author, True)
}

pub fn remove_client(
  state: FifoWorkQueueState,
  owner: Option(Int),
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  let #(jobs, returned_values) =
    sorted_jobs(state)
    |> list.fold(#(state.jobs, []), fn(acc, entry) {
      let #(jobs, returned_values) = acc
      let #(acquire_id, JobEntry(value, job_owner)) = entry
      case job_owner == owner {
        True -> #(
          dict.delete(jobs, acquire_id),
          list.append(returned_values, [value]),
        )
        False -> acc
      }
    })

  let queue = list.append(state.queue, returned_values)
  let events =
    returned_values
    |> list.map(fn(value) { Added(value, False, False) })
  #(FifoWorkQueueState(queue: queue, jobs: jobs), events)
}

pub fn on_disconnect_notify(
  state: FifoWorkQueueState,
  owner: Option(Int),
) -> List(FifoWorkQueueEvent) {
  sorted_jobs(state)
  |> list.filter_map(fn(entry) {
    let #(_, JobEntry(value, job_owner)) = entry
    case job_owner == owner {
      True -> Ok(LocalReleased(value, False))
      False -> Error(Nil)
    }
  })
}

pub fn rollback(
  state: FifoWorkQueueState,
  _operation: FifoWorkQueueOperation,
) -> #(FifoWorkQueueState, AcquireOutcome) {
  #(state, QueueEmpty)
}

pub fn apply_stashed_operation(
  state: FifoWorkQueueState,
  operation: FifoWorkQueueOperation,
) -> #(FifoWorkQueueState, FifoWorkQueueOperation) {
  #(state, operation)
}

fn apply_add_core(
  state: FifoWorkQueueState,
  value: Json,
  newly_added: Bool,
  local: Bool,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  let state =
    FifoWorkQueueState(..state, queue: list.append(state.queue, [value]))
  #(state, [Added(value, newly_added, local)])
}

fn apply_acquire_core(
  state: FifoWorkQueueState,
  acquire_id: String,
  author: Option(Int),
  local: Bool,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent), AcquireOutcome) {
  case dict.has_key(state.jobs, acquire_id), state.queue {
    True, _ -> #(state, [], AcquireIdInUse(acquire_id))
    False, [] -> #(state, [], QueueEmpty)
    False, [value, ..rest] -> {
      let state =
        FifoWorkQueueState(
          queue: rest,
          jobs: dict.insert(state.jobs, acquire_id, JobEntry(value, author)),
        )
      #(
        state,
        [Acquired(value, author, local)],
        AcquiredItem(acquire_id, value),
      )
    }
  }
}

fn apply_complete_core(
  state: FifoWorkQueueState,
  acquire_id: String,
  local: Bool,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  case dict.get(state.jobs, acquire_id) {
    Error(_) -> #(state, [])
    Ok(JobEntry(value, _)) -> {
      let state =
        FifoWorkQueueState(..state, jobs: dict.delete(state.jobs, acquire_id))
      #(state, [Completed(value, local)])
    }
  }
}

fn apply_release_core(
  state: FifoWorkQueueState,
  acquire_id: String,
  local: Bool,
) -> #(FifoWorkQueueState, List(FifoWorkQueueEvent)) {
  case dict.get(state.jobs, acquire_id) {
    Error(_) -> #(state, [])
    Ok(JobEntry(value, _)) -> {
      let state =
        FifoWorkQueueState(..state, jobs: dict.delete(state.jobs, acquire_id))
      apply_add_core(state, value, False, local)
    }
  }
}

fn sorted_jobs(state: FifoWorkQueueState) -> List(#(String, JobEntry)) {
  dict.to_list(state.jobs)
  |> list.sort(fn(a, b) { canonical_json.compare(a.0, b.0) })
}

fn jobs_to_dict(jobs: List(#(String, JobEntry))) -> Dict(String, JobEntry) {
  list.fold(jobs, dict.new(), fn(acc, entry) {
    let #(acquire_id, job) = entry
    dict.insert(acc, acquire_id, job)
  })
}
