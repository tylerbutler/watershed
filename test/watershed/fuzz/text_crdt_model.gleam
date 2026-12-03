import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import lattice_core/replica_id
import lattice_text/text.{type Text}
import qcheck
import watershed/fuzz/kernel_fuzz.{type KernelModel, Capabilities, KernelModel}
import watershed/text_crdt_kernel

pub type TextCommand {
  InsertCommand(index_seed: Int, value: String, delta: Option(Text))
  DeleteRangeCommand(start_seed: Int, end_seed: Int, delta: Option(Text))
  ReplaceRangeCommand(
    start_seed: Int,
    end_seed: Int,
    value: String,
    delta: Option(Text),
  )
  AppendCommand(value: String, delta: Option(Text))
}

fn delta_to_json(delta: Option(Text)) -> Json {
  case delta {
    None -> json.null()
    Some(delta) -> json.string(json.to_string(text.to_json(delta)))
  }
}

fn delta_decoder() -> decode.Decoder(Option(Text)) {
  decode.optional(decode.string)
  |> decode.then(fn(maybe_encoded) {
    case maybe_encoded {
      None -> decode.success(None)
      Some(encoded) ->
        case text.from_json(encoded) {
          Ok(delta) -> decode.success(Some(delta))
          Error(_) -> decode.failure(None, "text delta")
        }
    }
  })
}

fn operation_to_json(command: TextCommand) -> Json {
  case command {
    InsertCommand(index_seed, value, delta) ->
      json.object([
        #("tag", json.string("Insert")),
        #("index_seed", json.int(index_seed)),
        #("value", json.string(value)),
        #("delta", delta_to_json(delta)),
      ])
    DeleteRangeCommand(start_seed, end_seed, delta) ->
      json.object([
        #("tag", json.string("DeleteRange")),
        #("start_seed", json.int(start_seed)),
        #("end_seed", json.int(end_seed)),
        #("delta", delta_to_json(delta)),
      ])
    ReplaceRangeCommand(start_seed, end_seed, value, delta) ->
      json.object([
        #("tag", json.string("ReplaceRange")),
        #("start_seed", json.int(start_seed)),
        #("end_seed", json.int(end_seed)),
        #("value", json.string(value)),
        #("delta", delta_to_json(delta)),
      ])
    AppendCommand(value, delta) ->
      json.object([
        #("tag", json.string("Append")),
        #("value", json.string(value)),
        #("delta", delta_to_json(delta)),
      ])
  }
}

fn operation_decoder() -> decode.Decoder(TextCommand) {
  use tag <- decode.field("tag", decode.string)
  case tag {
    "Insert" -> {
      use index_seed <- decode.field("index_seed", decode.int)
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", delta_decoder())
      decode.success(InsertCommand(index_seed, value, delta))
    }
    "DeleteRange" -> {
      use start_seed <- decode.field("start_seed", decode.int)
      use end_seed <- decode.field("end_seed", decode.int)
      use delta <- decode.field("delta", delta_decoder())
      decode.success(DeleteRangeCommand(start_seed, end_seed, delta))
    }
    "ReplaceRange" -> {
      use start_seed <- decode.field("start_seed", decode.int)
      use end_seed <- decode.field("end_seed", decode.int)
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", delta_decoder())
      decode.success(ReplaceRangeCommand(start_seed, end_seed, value, delta))
    }
    "Append" -> {
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", delta_decoder())
      decode.success(AppendCommand(value, delta))
    }
    _ -> decode.failure(InsertCommand(0, "", None), "text command")
  }
}

/// A grapheme-heavy alphabet: plain ASCII, a combining-mark cluster
/// ("e" + U+0301 combining acute), a ZWJ-joined family emoji (many
/// codepoints, one grapheme), a simple emoji, a flag (regional-indicator
/// pair, one grapheme), three non-Latin scripts, and the empty string —
/// so generated commands naturally explore the no-operation paths
/// (`insert("")`, `append("")`, a zero-length `delete_range`/`replace_range`)
/// alongside real multi-grapheme edits.
fn alphabet() -> List(String) {
  let family =
    "👩" <> "\u{200D}" <> "👩" <> "\u{200D}" <> "👧" <> "\u{200D}" <> "👦"
  [
    "", "a", "b", "c", "e\u{0301}", "n\u{0303}", "😀", "👍", family, "🇺🇸", "日", "д",
    "अ",
  ]
}

fn value_for(seed: Int) -> String {
  let choices = alphabet()
  let assert Ok(value) =
    list.first(list.drop(choices, seed % list.length(choices)))
  value
}

/// A guaranteed non-empty fallback value, used where a command must
/// actually produce an operation (e.g. when a zero-length text needs seeding,
/// or `apply_stashed` must route *something* for a freshly generated command
/// that happened to be a no-operation).
fn fallback_value(seed: Int) -> String {
  case value_for(seed) {
    "" -> "x"
    other -> other
  }
}

fn operation_generator() -> qcheck.Generator(TextCommand) {
  qcheck.tuple4(
    qcheck.small_non_negative_int(),
    qcheck.small_non_negative_int(),
    qcheck.small_non_negative_int(),
    qcheck.small_non_negative_int(),
  )
  |> qcheck.map(fn(parts) {
    let value = value_for(parts.3)
    case parts.0 % 4 {
      0 -> InsertCommand(parts.1, value, None)
      1 -> DeleteRangeCommand(parts.1, parts.2, None)
      2 -> ReplaceRangeCommand(parts.1, parts.2, value, None)
      _ -> AppendCommand(value, None)
    }
  })
}

fn command_to_kernel_operation(
  command: TextCommand,
  context: String,
) -> text_crdt_kernel.TextCrdtOperation {
  case command {
    InsertCommand(index, value, Some(delta)) ->
      text_crdt_kernel.Insert(index, value, delta)
    DeleteRangeCommand(start, end, Some(delta)) ->
      text_crdt_kernel.DeleteRange(start, end, delta)
    ReplaceRangeCommand(start, end, value, Some(delta)) ->
      text_crdt_kernel.ReplaceRange(start, end, value, delta)
    AppendCommand(value, Some(delta)) -> text_crdt_kernel.Append(value, delta)
    InsertCommand(_, _, None)
    | DeleteRangeCommand(_, _, None)
    | ReplaceRangeCommand(_, _, _, None)
    | AppendCommand(_, None) ->
      panic as {
        context
        <> " received an op without a delta — submit/apply_stashed must rewrite ops before routing"
      }
  }
}

fn submit_insert(
  state: text_crdt_kernel.TextCrdtState,
  index_seed: Int,
  value: String,
) -> #(text_crdt_kernel.TextCrdtState, Option(TextCommand)) {
  let index = index_seed % { text_crdt_kernel.length(state) + 1 }
  let assert Ok(#(state, _events, submission)) =
    text_crdt_kernel.insert(state, index, value)
  case submission {
    None -> #(state, None)
    Some(text_crdt_kernel.Submission(operation, _message_id)) -> {
      let assert text_crdt_kernel.Insert(index, value, delta) = operation
      #(state, Some(InsertCommand(index, value, Some(delta))))
    }
  }
}

fn submit(
  state: text_crdt_kernel.TextCrdtState,
  command: TextCommand,
  _meta: kernel_fuzz.SubmitMeta,
) -> #(text_crdt_kernel.TextCrdtState, Option(TextCommand)) {
  let length = text_crdt_kernel.length(state)
  case command {
    InsertCommand(index_seed, value, _) ->
      submit_insert(state, index_seed, value)
    DeleteRangeCommand(start_seed, end_seed, _) -> {
      let a = start_seed % { length + 1 }
      let b = end_seed % { length + 1 }
      let start = int.min(a, b)
      let end = int.max(a, b)
      let assert Ok(#(state, _events, submission)) =
        text_crdt_kernel.delete_range(state, start, end)
      case submission {
        None -> #(state, None)
        Some(text_crdt_kernel.Submission(operation, _message_id)) -> {
          let assert text_crdt_kernel.DeleteRange(start, end, delta) = operation
          #(state, Some(DeleteRangeCommand(start, end, Some(delta))))
        }
      }
    }
    ReplaceRangeCommand(start_seed, end_seed, value, _) -> {
      let a = start_seed % { length + 1 }
      let b = end_seed % { length + 1 }
      let start = int.min(a, b)
      let end = int.max(a, b)
      submit_replace(state, start, end, value)
    }
    AppendCommand(value, _) -> {
      let #(state, _events, submission) = text_crdt_kernel.append(state, value)
      case submission {
        None -> #(state, None)
        Some(text_crdt_kernel.Submission(operation, _message_id)) -> {
          let assert text_crdt_kernel.Append(value, delta) = operation
          #(state, Some(AppendCommand(value, Some(delta))))
        }
      }
    }
  }
}

fn submit_replace(
  state: text_crdt_kernel.TextCrdtState,
  start: Int,
  end: Int,
  value: String,
) -> #(text_crdt_kernel.TextCrdtState, Option(TextCommand)) {
  let assert Ok(#(state, _events, submission)) =
    text_crdt_kernel.replace_range(state, start, end, value)
  case submission {
    None -> #(state, None)
    Some(text_crdt_kernel.Submission(operation, _message_id)) -> {
      let assert text_crdt_kernel.ReplaceRange(start, end, value, delta) =
        operation
      #(state, Some(ReplaceRangeCommand(start, end, value, Some(delta))))
    }
  }
}

fn apply_remote(
  state: text_crdt_kernel.TextCrdtState,
  command: TextCommand,
  _meta: kernel_fuzz.SequencedMeta,
) -> Result(text_crdt_kernel.TextCrdtState, String) {
  let #(state, _events) =
    text_crdt_kernel.apply_remote(
      state,
      command_to_kernel_operation(command, "apply_remote"),
    )
  Ok(state)
}

fn ack_local(
  state: text_crdt_kernel.TextCrdtState,
  command: TextCommand,
  _meta: kernel_fuzz.SequencedMeta,
) -> Result(text_crdt_kernel.TextCrdtState, String) {
  case
    text_crdt_kernel.ack_local(
      state,
      command_to_kernel_operation(command, "ack_local"),
    )
  {
    Ok(state) -> Ok(state)
    Error(text_crdt_kernel.UnexpectedAck(detail))
    | Error(text_crdt_kernel.UnexpectedRollback(detail)) -> Error(detail)
  }
}

fn rollback(
  state: text_crdt_kernel.TextCrdtState,
  command: TextCommand,
) -> text_crdt_kernel.TextCrdtState {
  case list.last(state.pending) {
    Error(_) -> state
    Ok(text_crdt_kernel.PendingOperation(_, message_id)) ->
      case
        text_crdt_kernel.rollback(
          state,
          command_to_kernel_operation(command, "rollback"),
          message_id,
        )
      {
        Ok(#(state, _events)) -> state
        Error(_) -> state
      }
  }
}

fn apply_stashed(
  state: text_crdt_kernel.TextCrdtState,
  command: TextCommand,
  meta: kernel_fuzz.SubmitMeta,
) -> #(text_crdt_kernel.TextCrdtState, TextCommand) {
  case command {
    InsertCommand(_, _, Some(_))
    | DeleteRangeCommand(_, _, Some(_))
    | ReplaceRangeCommand(_, _, _, Some(_))
    | AppendCommand(_, Some(_)) -> {
      let #(state, _events, _operation, _message_id) =
        text_crdt_kernel.apply_stashed_operation(
          state,
          command_to_kernel_operation(command, "apply_stashed"),
        )
      #(state, command)
    }
    InsertCommand(_, _, None)
    | DeleteRangeCommand(_, _, None)
    | ReplaceRangeCommand(_, _, _, None)
    | AppendCommand(_, None) ->
      case submit(state, command, meta) {
        #(state, Some(routed)) -> #(state, routed)
        #(state, None) -> {
          // The generated command happened to be a synchronous no-operation
          // (empty insert/append, or a zero-length delete/replace range).
          // A stash always holds a previously-decided *real* edit, so fall
          // back to a guaranteed non-empty append rather than routing
          // nothing — `apply_stashed`'s signature always returns an operation.
          let #(state, _events, submission) =
            text_crdt_kernel.append(state, fallback_value(1))
          let assert Some(text_crdt_kernel.Submission(operation, _message_id)) =
            submission
          let assert text_crdt_kernel.Append(value, delta) = operation
          #(state, AppendCommand(value, Some(delta)))
        }
      }
  }
}

fn load_from_synced(
  state: text_crdt_kernel.TextCrdtState,
  id: Int,
) -> text_crdt_kernel.TextCrdtState {
  let raw = json.to_string(text_crdt_kernel.summary(state))
  let assert Ok(loaded) =
    text_crdt_kernel.from_summary(
      raw,
      replica_id.new("client-" <> int.to_string(id)),
    )
  loaded
}

pub fn model() -> KernelModel(
  text_crdt_kernel.TextCrdtState,
  TextCommand,
  String,
) {
  KernelModel(
    name: "text_crdt",
    init: fn(id) {
      text_crdt_kernel.new(replica_id.new("client-" <> int.to_string(id)))
    },
    submit: submit,
    apply_remote: apply_remote,
    ack_local: ack_local,
    observe: text_crdt_kernel.value,
    gen_operation: operation_generator(),
    check: Some(text_crdt_kernel.check_cache_coherence),
    canonicalize: None,
    ack_preserves_view: True,
    operation_to_json: operation_to_json,
    operation_decoder: operation_decoder(),
    capabilities: Capabilities(
      load_from_synced: Some(load_from_synced),
      oracle: None,
      rollback: Some(rollback),
      resubmit: None,
      apply_stashed: Some(apply_stashed),
      react: None,
      remove_member: None,
    ),
  )
}
