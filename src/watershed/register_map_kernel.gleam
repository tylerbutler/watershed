//// Pure port of FluidFramework's ConsensusRegisterCollection core semantics.
////
//// This kernel is not optimistic, the same as `claims_kernel`. A local write
//// is not visible until its operation sequences. Unlike claims, the kernel
//// keeps every sequenced write as a version. It updates the atomic slot only
//// if the write knew the current atomic version (`reference_sequence_number >=
//// atomic.sequence_number`).

import gleam/dict.{type Dict}
import gleam/json.{type Json}
import gleam/list
import gleam/string

pub type RegisterMapState {
  RegisterMapState(registers: Dict(String, Register))
}

pub type Register {
  /// `atomic` is the linearizable winner. `versions` contains every value that
  /// is still concurrent, in sequence order, oldest first. An invariant keeps
  /// `versions` non-empty.
  Register(atomic: VersionedValue, versions: List(VersionedValue))
}

pub type VersionedValue {
  VersionedValue(value: Json, sequence_number: Int)
}

/// The one register-collection operation. `reference_sequence_number` is the
/// last sequence number that the author saw at submit time. A resubmit keeps
/// that value.
pub type WriteOperation {
  Write(key: String, value: Json, reference_sequence_number: Int)
}

pub type RegisterMapEvent {
  /// The kernel emits this event only when the atomic (linearizable) value
  /// changes.
  AtomicChanged(key: String, value: Json, local: Bool)
  /// The kernel emits this event for every sequenced write, including a write
  /// that does not win the atomic slot.
  VersionChanged(key: String, value: Json, local: Bool)
}

pub type ReadPolicy {
  Atomic
  Lww
}

pub fn new() -> RegisterMapState {
  RegisterMapState(registers: dict.new())
}

/// Build the committed state from the summary entries. The summary contains
/// the sequence numbers, so the atomic compare-and-set and the version pruning
/// continue to work after a load.
pub fn from_summary(entries: List(#(String, Register))) -> RegisterMapState {
  let registers =
    list.fold(entries, dict.new(), fn(acc, entry) {
      let #(key, register) = entry
      dict.insert(acc, key, register)
    })
  RegisterMapState(registers: registers)
}

/// The summary entries in a stable order, sorted by key.
pub fn summary_registers(state: RegisterMapState) -> List(#(String, Register)) {
  dict.to_list(state.registers)
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

/// The committed value for `key` under `policy`. The result is `Error(Nil)` if
/// the key has no sequenced data. This read gives committed data only, and a
/// pending local write is not visible.
pub fn read(
  state: RegisterMapState,
  key: String,
  policy: ReadPolicy,
) -> Result(Json, Nil) {
  case dict.get(state.registers, key) {
    Error(Nil) -> Error(Nil)
    Ok(Register(atomic, versions)) ->
      case policy {
        Atomic -> Ok(atomic.value)
        Lww ->
          case list.last(versions) {
            Ok(VersionedValue(value, _)) -> Ok(value)
            Error(Nil) -> Error(Nil)
          }
      }
  }
}

/// Every committed version for `key`, oldest first. The result is `Error(Nil)`
/// if the key is absent.
pub fn read_versions(
  state: RegisterMapState,
  key: String,
) -> Result(List(Json), Nil) {
  case dict.get(state.registers, key) {
    Error(Nil) -> Error(Nil)
    Ok(Register(_, versions)) ->
      Ok(list.map(versions, fn(version) { version.value }))
  }
}

pub fn keys(state: RegisterMapState) -> List(String) {
  dict.keys(state.registers) |> list.sort(string.compare)
}

/// The attached submit path. Build an operation with the last-seen sequence
/// number that the runtime supplies. The state does not change, because a read
/// is not optimistic.
pub fn write(
  _state: RegisterMapState,
  key: String,
  value: Json,
  last_seen_sequence_number: Int,
) -> WriteOperation {
  Write(key, value, last_seen_sequence_number)
}

/// The detached apply path. There is no sequencer yet, so
/// `reference_sequence_number` and `sequence_number` are both zero.
pub fn write_detached(
  state: RegisterMapState,
  key: String,
  value: Json,
) -> #(RegisterMapState, List(RegisterMapEvent)) {
  let #(state, _is_winner, events) = apply_write(state, key, value, 0, 0, True)
  #(state, events)
}

pub fn apply_remote(
  state: RegisterMapState,
  operation: WriteOperation,
  sequence_number: Int,
) -> #(RegisterMapState, List(RegisterMapEvent)) {
  let #(state, _is_winner, events) =
    apply_write(
      state,
      operation.key,
      operation.value,
      operation.reference_sequence_number,
      sequence_number,
      False,
    )
  #(state, events)
}

pub fn ack_local(
  state: RegisterMapState,
  operation: WriteOperation,
  sequence_number: Int,
) -> #(RegisterMapState, List(RegisterMapEvent), Bool) {
  let #(state, is_winner, events) =
    apply_write(
      state,
      operation.key,
      operation.value,
      operation.reference_sequence_number,
      sequence_number,
      True,
    )
  #(state, events, is_winner)
}

/// A rollback resolves the deferred write result as false. There is no pending
/// kernel state to undo, because a write is not visible until its ack.
pub fn rollback(
  state: RegisterMapState,
  _operation: WriteOperation,
) -> #(RegisterMapState, Bool) {
  #(state, False)
}

/// The kernel resubmits a stashed operation without a change. In particular, it
/// keeps `reference_sequence_number`.
pub fn apply_stashed_operation(
  state: RegisterMapState,
  operation: WriteOperation,
) -> #(RegisterMapState, WriteOperation) {
  #(state, operation)
}

fn apply_write(
  state: RegisterMapState,
  key: String,
  value: Json,
  reference_sequence_number: Int,
  sequence_number: Int,
  local: Bool,
) -> #(RegisterMapState, Bool, List(RegisterMapEvent)) {
  let new_version = VersionedValue(value, sequence_number)
  let #(register, is_winner) = case dict.get(state.registers, key) {
    Error(_) -> #(Register(new_version, [new_version]), True)
    Ok(Register(atomic, versions)) -> {
      let is_winner = reference_sequence_number >= atomic.sequence_number
      let atomic = case is_winner {
        True -> new_version
        False -> atomic
      }
      let versions =
        versions
        |> list.drop_while(fn(version) {
          version.sequence_number <= reference_sequence_number
        })
        |> list.append([new_version])
      #(Register(atomic, versions), is_winner)
    }
  }
  let state =
    RegisterMapState(registers: dict.insert(state.registers, key, register))
  let events = case is_winner {
    True -> [
      AtomicChanged(key, value, local),
      VersionChanged(key, value, local),
    ]
    False -> [VersionChanged(key, value, local)]
  }
  #(state, is_winner, events)
}
