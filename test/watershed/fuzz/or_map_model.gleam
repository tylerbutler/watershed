//// `KernelModel` for `or_map_kernel` in TallyMode.
////
//// ## Oracle soundness
////
//// The oracle is independent of the CRDT merge. It models only the sequenced
//// log: every increment adds a live dot and contributes its amount to that
//// key's cumulative tally; every remove keeps only dots that the remover had
//// not observed when it submitted. A remover observes (i) all delivered
//// operations with sequence number `<= reference_sequence_number` and (ii) its
//// own pending operations, which are exactly that same author's earlier log
//// entries. Therefore a dot survives `CommandRemove(key,
//// reference_sequence_number)` iff `dot.sequence_number >
//// reference_sequence_number && dot.author != remover`.
////
//// Each write carries its author's cumulative tally. Generation floors select
//// which writes can contribute after a removal and re-add.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import lattice_core/replica_id.{type ReplicaId}
import lattice_maps/or_map
import qcheck
import watershed/fuzz/kernel_fuzz.{
  type KernelModel, type LogEntry, Capabilities, KernelModel,
}
import watershed/fuzz/or_map_metadata.{type Generation}
import watershed/or_map_kernel.{
  type ORMapDelta, type OrMapState, Increment, PendingOperation, Remove,
  TallyMode,
}

pub type OrMapCommand {
  CommandIncrement(key: String, amount: Int, delta: Option(ORMapDelta))
  CommandRemove(
    key: String,
    reference_sequence_number: Int,
    delta: Option(ORMapDelta),
  )
}

type OracleState {
  OracleState(
    dots: Dict(String, List(#(Int, Int))),
    tallies: Dict(#(String, Int), Int),
    own: Dict(#(String, Int), Int),
    generations: Dict(String, Generation),
  )
}

fn client_replica_id(id: Int) -> ReplicaId {
  replica_id.new("client-" <> int.to_string(id))
}

fn delta_to_json(delta: Option(ORMapDelta)) -> json.Json {
  case delta {
    None -> json.null()
    Some(delta) -> json.string(json.to_string(or_map.delta_to_json(delta)))
  }
}

pub fn operation_to_json(command: OrMapCommand) -> json.Json {
  case command {
    CommandIncrement(key, amount, delta) ->
      json.object([
        #("tag", json.string("Increment")),
        #("key", json.string(key)),
        #("amount", json.int(amount)),
        #("delta", delta_to_json(delta)),
      ])
    CommandRemove(key, reference_sequence_number, delta) ->
      json.object([
        #("tag", json.string("Remove")),
        #("key", json.string(key)),
        #("ref_seq", json.int(reference_sequence_number)),
        #("delta", delta_to_json(delta)),
      ])
  }
}

fn delta_decoder() -> decode.Decoder(Option(ORMapDelta)) {
  decode.optional(decode.string)
  |> decode.then(fn(maybe_encoded) {
    case maybe_encoded {
      None -> decode.success(None)
      Some(encoded) ->
        case or_map.delta_from_json(encoded) {
          Ok(delta) -> decode.success(Some(delta))
          Error(_) -> decode.failure(None, "ORMapDelta")
        }
    }
  })
}

pub fn operation_decoder() -> decode.Decoder(OrMapCommand) {
  use tag <- decode.field("tag", decode.string)
  case tag {
    "Increment" -> {
      use key <- decode.field("key", decode.string)
      use amount <- decode.field("amount", decode.int)
      use delta <- decode.field("delta", delta_decoder())
      decode.success(CommandIncrement(key, amount, delta))
    }
    "Remove" -> {
      use key <- decode.field("key", decode.string)
      use reference_sequence_number <- decode.field("ref_seq", decode.int)
      use delta <- decode.field("delta", delta_decoder())
      decode.success(CommandRemove(key, reference_sequence_number, delta))
    }
    _ -> decode.failure(CommandIncrement("", 0, None), "Increment or Remove")
  }
}

fn key_from_int(n: Int) -> String {
  case n % 2 {
    0 -> "a"
    _ -> "b"
  }
}

fn amount_from_int(n: Int) -> Int {
  n % 21 - 10
}

fn operation_from_ints(kind: Int, key: Int, amount: Int) -> OrMapCommand {
  case kind % 4 {
    0 -> CommandRemove(key_from_int(key), 0, None)
    _ -> CommandIncrement(key_from_int(key), amount_from_int(amount), None)
  }
}

fn operation_generator() -> qcheck.Generator(OrMapCommand) {
  qcheck.tuple3(
    qcheck.small_non_negative_int(),
    qcheck.small_non_negative_int(),
    qcheck.small_non_negative_int(),
  )
  |> qcheck.map(fn(ints) { operation_from_ints(ints.0, ints.1, ints.2) })
}

fn command_to_kernel_operation(
  command: OrMapCommand,
  context: String,
) -> or_map_kernel.OrMapOperation {
  case command {
    CommandIncrement(key, amount, Some(delta)) -> Increment(key, amount, delta)
    CommandRemove(key, _reference_sequence_number, Some(delta)) ->
      Remove(key, delta)
    CommandIncrement(_, _, None) | CommandRemove(_, _, None) ->
      panic as {
        context
        <> " received an op without a delta — submit/apply_stashed must rewrite ops before routing"
      }
  }
}

fn submit(
  state: OrMapState,
  command: OrMapCommand,
  meta: kernel_fuzz.SubmitMeta,
) -> #(OrMapState, Option(OrMapCommand)) {
  case command {
    CommandIncrement(key, amount, _) -> {
      let assert Ok(#(state, _events, operation, _message_id)) =
        or_map_kernel.increment(state, key, amount)
      let assert Increment(_, _, delta) = operation
      #(state, Some(CommandIncrement(key, amount, Some(delta))))
    }
    CommandRemove(key, _, _) -> {
      let assert Ok(#(state, _events, operation, _message_id)) =
        or_map_kernel.remove(state, key)
      let assert Remove(_, delta) = operation
      #(
        state,
        Some(CommandRemove(key, meta.last_seen_sequence_number, Some(delta))),
      )
    }
  }
}

fn apply_remote(
  state: OrMapState,
  command: OrMapCommand,
  _meta: kernel_fuzz.SequencedMeta,
) -> Result(OrMapState, String) {
  case
    or_map_kernel.apply_remote(
      state,
      command_to_kernel_operation(command, "apply_remote"),
    )
  {
    Ok(#(state, _events)) -> Ok(state)
    Error(or_map_kernel.UnexpectedAck(detail)) -> Error(detail)
    Error(or_map_kernel.UnexpectedRollback(detail)) -> Error(detail)
    Error(or_map_kernel.ModeMismatch(detail)) -> Error(detail)
    Error(or_map_kernel.CorruptDelta(detail)) -> Error(detail)
    Error(or_map_kernel.NegativeTally(detail))
    | Error(or_map_kernel.InvalidSetState(detail))
    | Error(or_map_kernel.CounterExhausted(detail)) -> Error(detail)
  }
}

fn ack_local(
  state: OrMapState,
  command: OrMapCommand,
  _meta: kernel_fuzz.SequencedMeta,
) -> Result(OrMapState, String) {
  case
    or_map_kernel.ack_local(
      state,
      command_to_kernel_operation(command, "ack_local"),
    )
  {
    Ok(state) -> Ok(state)
    Error(or_map_kernel.UnexpectedAck(detail)) -> Error(detail)
    Error(or_map_kernel.UnexpectedRollback(detail)) -> Error(detail)
    Error(or_map_kernel.ModeMismatch(detail)) -> Error(detail)
    Error(or_map_kernel.CorruptDelta(detail)) -> Error(detail)
    Error(or_map_kernel.NegativeTally(detail))
    | Error(or_map_kernel.InvalidSetState(detail))
    | Error(or_map_kernel.CounterExhausted(detail)) -> Error(detail)
  }
}

fn rollback(state: OrMapState, command: OrMapCommand) -> OrMapState {
  case list.last(or_map_kernel.pending(state)) {
    Error(_) -> state
    Ok(PendingOperation(_, message_id)) ->
      case
        or_map_kernel.rollback(
          state,
          command_to_kernel_operation(command, "rollback"),
          message_id,
        )
      {
        Ok(#(new_state, _events)) -> new_state
        Error(_) -> state
      }
  }
}

fn apply_stashed(
  state: OrMapState,
  command: OrMapCommand,
  meta: kernel_fuzz.SubmitMeta,
) -> #(OrMapState, OrMapCommand) {
  case submit(state, command, meta) {
    #(state, Some(routed)) -> #(state, routed)
    #(state, None) -> #(state, command)
  }
}

fn add_dot(
  dots: Dict(String, List(#(Int, Int))),
  key: String,
  dot: #(Int, Int),
) -> Dict(String, List(#(Int, Int))) {
  let existing = dict.get(dots, key) |> result.unwrap([])
  dict.insert(dots, key, list.append(existing, [dot]))
}

fn remove_observed_dots(
  dots: Dict(String, List(#(Int, Int))),
  key: String,
  author: Int,
  reference_sequence_number: Int,
) -> Dict(String, List(#(Int, Int))) {
  let remaining =
    dict.get(dots, key)
    |> result.unwrap([])
    |> list.filter(fn(dot) {
      dot.1 > reference_sequence_number && dot.0 != author
    })
  case remaining {
    [] -> dict.delete(dots, key)
    _ -> dict.insert(dots, key, remaining)
  }
}

fn apply_oracle_operation(
  state: OracleState,
  entry: #(Int, #(Int, OrMapCommand)),
) -> OracleState {
  let #(sequence_number, #(author, command)) = entry
  let state = case command {
    CommandIncrement(key, amount, _) ->
      OracleState(
        ..state,
        own: dict.insert(
          state.own,
          #(key, author),
          result.unwrap(dict.get(state.own, #(key, author)), 0) + amount,
        ),
      )
    CommandRemove(..) -> state
  }
  let assert Some(delta) = command.delta
  let assert Ok(entries) =
    json.parse(
      or_map.delta_to_json(delta) |> json.to_string,
      or_map_metadata.entries_decoder(),
    )
  case entries {
    [] -> state
    [entry] -> {
      let previous = dict.get(state.generations, command.key)
      let comparison = case previous {
        Error(Nil) -> order.Gt
        Ok(generation) -> or_map_metadata.compare(entry.generation, generation)
      }
      case comparison {
        order.Lt -> state
        order.Eq | order.Gt -> {
          let state = case comparison {
            order.Gt ->
              OracleState(
                ..state,
                dots: dict.delete(state.dots, command.key),
                tallies: dict.filter(state.tallies, fn(key, _) {
                  key.0 != command.key
                }),
                generations: dict.insert(
                  state.generations,
                  command.key,
                  entry.generation,
                ),
              )
            order.Eq | order.Lt -> state
          }
          case command {
            CommandIncrement(key, _, _) ->
              OracleState(
                ..state,
                dots: add_dot(state.dots, key, #(author, sequence_number)),
                tallies: dict.insert(
                  state.tallies,
                  #(key, author),
                  result.unwrap(dict.get(state.own, #(key, author)), 0),
                ),
              )
            CommandRemove(key, reference_sequence_number, _) ->
              OracleState(
                ..state,
                dots: remove_observed_dots(
                  state.dots,
                  key,
                  author,
                  reference_sequence_number,
                ),
              )
          }
        }
      }
    }
    _ -> panic as "Expected a single-key OR-map delta."
  }
}

pub fn oracle(entries: List(LogEntry(OrMapCommand))) -> List(#(String, Int)) {
  let state =
    kernel_fuzz.log_operations(entries)
    |> list.index_map(fn(entry, i) { #(i + 1, entry) })
    |> list.fold(
      OracleState(dict.new(), dict.new(), dict.new(), dict.new()),
      apply_oracle_operation,
    )

  dict.keys(state.dots)
  |> list.sort(by: string.compare)
  |> list.filter_map(fn(key) {
    case dict.get(state.dots, key) {
      Ok([_, ..]) ->
        Ok(#(
          key,
          dict.fold(state.tallies, 0, fn(total, entry, value) {
            case entry.0 == key {
              True -> total + value
              False -> total
            }
          }),
        ))
      _ -> Error(Nil)
    }
  })
}

fn observe(state: OrMapState) -> List(#(String, Int)) {
  or_map_kernel.entries(state)
  |> list.map(fn(entry) {
    let assert or_map_kernel.Tally(value) = entry.1
    #(entry.0, value)
  })
}

fn load_from_synced(state: OrMapState, id: Int) -> OrMapState {
  let summary_json = json.to_string(or_map_kernel.summary(state))
  case or_map_kernel.from_summary(summary_json, client_replica_id(id)) {
    Ok(loaded) -> loaded
    Error(_) ->
      panic as "load_from_synced could not decode the OR-map summary it just encoded"
  }
}

pub fn model() -> KernelModel(OrMapState, OrMapCommand, List(#(String, Int))) {
  KernelModel(
    name: "or_map",
    init: fn(id) { or_map_kernel.new(client_replica_id(id), TallyMode) },
    submit: submit,
    apply_remote: apply_remote,
    ack_local: ack_local,
    observe: observe,
    gen_operation: operation_generator(),
    check: Some(or_map_kernel.check_cache_coherence),
    canonicalize: None,
    ack_preserves_view: True,
    operation_to_json: operation_to_json,
    operation_decoder: operation_decoder(),
    capabilities: Capabilities(
      load_from_synced: Some(load_from_synced),
      oracle: Some(oracle),
      rollback: Some(rollback),
      resubmit: None,
      apply_stashed: Some(apply_stashed),
      react: None,
      remove_member: None,
    ),
  )
}
