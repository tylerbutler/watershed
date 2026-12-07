import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import penlight/testing
import simplifile
import test_support/expect
import watershed/json_ot.{type JsonValue, VNull, VObject, VString}
import watershed/rich_text_ot
import watershed/rich_text_ot/attribute_map
import watershed/rich_text_ot/operation_iterator
import watershed/rich_text_ot/utf16

const fixture_directory = "test/fixtures/rich_text_ot"

@target(javascript)
@external(javascript, "./algorithm_work_ffi.mjs", "listWork")
fn list_work(work: fn() -> Nil) -> Int

@target(javascript)
pub fn algorithm_hotpaths_delta_builder_linear_list_work_test() -> Nil {
  let small = list_work(fn() { alternating_builder(64, False) })
  let large = list_work(fn() { alternating_builder(128, False) })
  assert small > 0
  assert large <= small * 3 as "Delta append traverses the accumulated prefix"
}

@target(javascript)
pub fn algorithm_hotpaths_document_builder_linear_list_work_test() -> Nil {
  let small = list_work(fn() { alternating_builder(64, True) })
  let large = list_work(fn() { alternating_builder(128, True) })
  assert small > 0
  assert large <= small * 3 as "Document append rebuilds the accumulated prefix"
}

@target(javascript)
fn alternating_builder(count: Int, document: Bool) -> Nil {
  let marked = rich_text_ot.attributes([#("mark", VString("yes"))])
  let steps = list.repeat(Nil, count)
  case document {
    True -> {
      let value =
        list.index_fold(
          steps,
          rich_text_ot.empty_document(),
          fn(value, _, index) {
            let attributes = case index % 2 {
              0 -> marked
              _ -> attribute_map.empty()
            }
            let assert Ok(value) =
              rich_text_ot.document_insert_text(value, "x", attributes)
            value
          },
        )
      rich_text_ot.document_to_operations(value)
      |> list.length
      |> expect.to_equal(count)
    }
    False -> {
      let value =
        list.index_fold(steps, rich_text_ot.empty_delta(), fn(value, _, index) {
          let attributes = case index % 2 {
            0 -> marked
            _ -> attribute_map.empty()
          }
          let assert Ok(value) =
            rich_text_ot.delta_insert_text(value, "x", attributes)
          value
        })
      rich_text_ot.delta_to_operations(value)
      |> list.length
      |> expect.to_equal(count)
    }
  }
}

pub fn cross_runtime_attribute_key_order_test() -> Nil {
  let attributes =
    rich_text_ot.attributes([
      #("\u{10000}", VString("astral")),
      #("\u{e000}", VString("bmp")),
      #("a", VString("ascii")),
    ])
  attribute_map.to_list(attributes)
  |> expect.to_equal([
    #("a", VString("ascii")),
    #("\u{e000}", VString("bmp")),
    #("\u{10000}", VString("astral")),
  ])
}

pub fn cross_runtime_nested_attributes_round_trip_test() -> Nil {
  let attributes =
    rich_text_ot.attributes([
      #(
        "nested",
        VObject([
          #("z", VString("discarded")),
          #(
            "a",
            json_ot.VArray([
              VObject([
                #("\u{10000}", json_ot.VNumber(json_ot.NFloat(1.5))),
                #("\u{e000}", json_ot.VNumber(json_ot.NInt(2))),
              ]),
              VNull,
              VString("last"),
            ]),
          ),
          #("z", VString("kept")),
        ]),
      ),
    ])
  let assert Ok(document) =
    rich_text_ot.document_insert_text(
      rich_text_ot.empty_document(),
      "x",
      attributes,
    )
  let assert Ok(round_trip) =
    rich_text_ot.parse_document(encoded_document(document))
  round_trip |> expect.to_equal(document)
  attribute_map.to_list(attributes)
  |> expect.to_equal([
    #(
      "nested",
      VObject([
        #(
          "a",
          json_ot.VArray([
            VObject([
              #("\u{e000}", json_ot.VNumber(json_ot.NInt(2))),
              #("\u{10000}", json_ot.VNumber(json_ot.NFloat(1.5))),
            ]),
            VNull,
            VString("last"),
          ]),
        ),
        #("z", VString("kept")),
      ]),
    ),
  ])
}

pub fn rich_text_ot_fixture_test() -> Nil {
  let assert Ok(files) = simplifile.read_directory(fixture_directory)
  let files =
    files
    |> list.filter(string.ends_with(_, ".json"))
    |> list.sort(string.compare)
  assert files != [] as "No rich text fixtures found"
  let failures =
    list.filter_map(files, fn(file) {
      case testing.capture(fn() { replay_fixture(file) }) {
        Ok(Nil) -> Error(Nil)
        Error(message) -> Ok(#(file, message))
      }
    })
  assert failures == []
}

pub fn normalization_and_malformed_input_test() -> Nil {
  let assert Ok(delta) =
    rich_text_ot.parse_delta(
      "[{\"delete\":1},{\"insert\":\"a\"},{\"delete\":2},{\"retain\":3}]",
    )
  encoded_delta(delta) |> expect.to_equal("[{\"insert\":\"a\"},{\"delete\":3}]")
  rich_text_ot.parse_delta("[{\"insert\":null}]")
  |> expect.to_equal(
    Error(rich_text_ot.Malformed("operation 0", "null insert is invalid")),
  )
  rich_text_ot.parse_delta("[{\"retain\":0}]")
  |> expect.to_equal(
    Error(rich_text_ot.Malformed(
      "operation 0",
      "retain must be a positive integer",
    )),
  )
  rich_text_ot.parse_delta("[{\"insert\":\"x\",\"delete\":1}]")
  |> expect.to_equal(
    Error(rich_text_ot.Malformed(
      "operation 0",
      "must have exactly one action key",
    )),
  )
  rich_text_ot.parse_delta("[{\"insert\":\"x\",\"unknown\":true}]")
  |> expect.to_equal(
    Error(rich_text_ot.Malformed("operation 0", "contains an unknown field")),
  )
}

pub fn compose_apply_invert_and_utf16_test() -> Nil {
  utf16.boundary("A😀B", 2) |> expect.to_equal(False)
  let assert Ok(base) = rich_text_ot.parse_document("[{\"insert\":\"A😀B\"}]")
  let assert Ok(delta) =
    rich_text_ot.parse_delta(
      "[{\"retain\":1},{\"insert\":\"x\"},{\"delete\":2}]",
    )
  let assert Ok(applied) = rich_text_ot.apply(base, delta)
  encoded_document(applied) |> expect.to_equal("[{\"insert\":\"AxB\"}]")
  let assert Ok(inverse) = rich_text_ot.invert(delta, base)
  let assert Ok(restored) = rich_text_ot.apply(applied, inverse)
  restored |> expect.to_equal(base)
  rich_text_ot.parse_document("[{\"insert\":\"A😀B\"}]")
  |> expect.to_equal(Ok(base))
  let assert Ok(split) =
    rich_text_ot.parse_delta("[{\"retain\":2},{\"delete\":1}]")
  rich_text_ot.apply(base, split)
  |> expect.to_equal(Error(rich_text_ot.InvalidBoundary(2)))
}

pub fn direct_algebra_surrogate_boundaries_are_checked_test() -> Nil {
  let assert Ok(emoji) = rich_text_ot.parse_delta("[{\"insert\":\"😀\"}]")
  let assert Ok(split) =
    rich_text_ot.parse_delta("[{\"retain\":1},{\"delete\":1}]")

  // Compose must split the left insert at this boundary, so it reports the
  // UTF-16 offset rather than leaking the iterator's old pattern-match panic.
  rich_text_ot.compose(emoji, split)
  |> expect.to_equal(Error(rich_text_ot.InvalidBoundary(1)))

  let assert Ok(base) = rich_text_ot.parse_document("[{\"insert\":\"😀\"}]")
  rich_text_ot.invert(split, base)
  |> expect.to_equal(Error(rich_text_ot.InvalidBoundary(1)))

  // Transform itself does not split inserts in Quill's control flow, but its
  // public checked Result ensures any iterator split is typed rather than raw.
  case rich_text_ot.transform(split, emoji, rich_text_ot.Left) {
    Ok(_) -> Nil
    Error(error) ->
      panic as { "unexpected transform error: " <> string.inspect(error) }
  }
}

pub fn rich_text_ot_compose_consumes_prioritized_emoji_insert_whole_test() -> Nil {
  let assert Ok(emoji) = rich_text_ot.parse_delta("[{\"insert\":\"😀\"}]")
  [
    #("[{\"insert\":\"x\"}]", "[{\"insert\":\"😀x\"}]"),
    #("[{\"delete\":1}]", "[{\"insert\":\"😀\"},{\"delete\":1}]"),
    #(
      "[{\"retain\":1,\"attributes\":{\"bold\":true}}]",
      "[{\"insert\":\"😀\"},{\"retain\":1,\"attributes\":{\"bold\":true}}]",
    ),
  ]
  |> list.each(fn(test_case) {
    let assert Ok(first) = rich_text_ot.parse_delta(test_case.0)
    let assert Ok(composed) = rich_text_ot.compose(first, emoji)
    encoded_delta(composed) |> expect.to_equal(test_case.1)
    let assert Ok(decoded) = rich_text_ot.parse_delta(encoded_delta(composed))
    decoded |> expect.to_equal(composed)
    rich_text_ot.length(decoded) |> expect.to_equal(3)
  })
}

pub fn rich_text_ot_delta_embed_builder_rejects_strings_and_null_test() -> Nil {
  [VString(""), VString("x"), VString("hello"), VString("😀"), VNull]
  |> list.each(fn(embed) {
    let _ =
      rich_text_ot.delta_insert_embed(
        rich_text_ot.empty_delta(),
        embed,
        rich_text_ot.attributes([]),
      )
      |> expect.to_be_error()
    Nil
  })
}

pub fn rich_text_ot_document_embed_builder_rejects_strings_and_null_test() -> Nil {
  [VString(""), VString("x"), VString("hello"), VString("😀"), VNull]
  |> list.each(fn(embed) {
    let _ =
      rich_text_ot.document_insert_embed(
        rich_text_ot.empty_document(),
        embed,
        rich_text_ot.attributes([]),
      )
      |> expect.to_be_error()
    Nil
  })
}

pub fn rich_text_ot_operation_embed_constructor_rejects_strings_and_null_test() -> Nil {
  [VString(""), VString("x"), VString("hello"), VString("😀"), VNull]
  |> list.each(fn(embed) {
    let _ =
      rich_text_ot.insert_embed(embed, rich_text_ot.attributes([]))
      |> expect.to_be_error()
    Nil
  })
}

pub fn rich_text_ot_embed_constructor_preserves_valid_values_test() -> Nil {
  [
    json_ot.VBool(False),
    json_ot.VNumber(json_ot.NInt(42)),
    json_ot.VArray([VString("hello"), VNull]),
    VObject([#("image", VString("example.png"))]),
  ]
  |> list.each(fn(embed) {
    let assert Ok(operation) =
      rich_text_ot.insert_embed(embed, rich_text_ot.attributes([]))
    operation
    |> expect.to_equal(operation_iterator.InsertEmbed(
      embed,
      rich_text_ot.attributes([]),
    ))
    let assert Ok(delta) =
      rich_text_ot.delta_insert_embed(
        rich_text_ot.empty_delta(),
        embed,
        rich_text_ot.attributes([]),
      )
    let assert Ok(decoded) = rich_text_ot.parse_delta(encoded_delta(delta))
    decoded |> expect.to_equal(delta)
    rich_text_ot.length(decoded) |> expect.to_equal(1)
  })
}

pub fn rich_text_ot_text_and_embed_round_trips_preserve_lengths_test() -> Nil {
  let assert Ok(delta) =
    rich_text_ot.empty_delta()
    |> rich_text_ot.delta_insert_text("A😀", rich_text_ot.attributes([]))
  let assert Ok(delta) =
    rich_text_ot.delta_insert_embed(
      delta,
      VObject([#("image", VString("example.png"))]),
      rich_text_ot.attributes([]),
    )
  let assert Ok(decoded) = rich_text_ot.parse_delta(encoded_delta(delta))
  decoded |> expect.to_equal(delta)
  rich_text_ot.length(delta) |> expect.to_equal(4)
  rich_text_ot.length(decoded) |> expect.to_equal(4)
  let assert Ok(document) =
    rich_text_ot.apply(rich_text_ot.empty_document(), decoded)
  rich_text_ot.document_length(document) |> expect.to_equal(4)
  let assert Ok(decoded_document) =
    rich_text_ot.parse_document(encoded_document(document))
  decoded_document |> expect.to_equal(document)
  rich_text_ot.document_length(decoded_document) |> expect.to_equal(4)
}

pub fn delete_then_insert_cursor_and_selection_test() -> Nil {
  // The retain holds the insertion after the deleted prefix in canonical
  // operation order. The delete must leave `offset` unchanged so the cursor
  // and range collapse before later operations are considered.
  let assert Ok(delta) =
    rich_text_ot.parse_delta(
      "[{\"delete\":5},{\"retain\":1},{\"insert\":\"abc\"}]",
    )

  // Local priority reaches the later insertion after the deletion.
  rich_text_ot.transform_position(delta, 6, True) |> expect.to_equal(Ok(4))
  let assert Ok(cursor) = rich_text_ot.selection(6, 0)
  rich_text_ot.transform_selection(delta, cursor, True)
  |> expect.to_equal(Ok(rich_text_ot.Selection(4, 0)))

  // Remote priority leaves the cursor at the retained boundary.
  rich_text_ot.transform_position(delta, 6, False) |> expect.to_equal(Ok(1))
  rich_text_ot.transform_selection(delta, cursor, False)
  |> expect.to_equal(Ok(rich_text_ot.Selection(1, 0)))
}

pub fn same_position_side_and_selection_test() -> Nil {
  let assert Ok(a) = rich_text_ot.parse_delta("[{\"insert\":\"A\"}]")
  let assert Ok(b) = rich_text_ot.parse_delta("[{\"insert\":\"B\"}]")
  let assert Ok(left) = rich_text_ot.transform(a, b, rich_text_ot.Left)
  left
  |> encoded_delta
  |> expect.to_equal("[{\"retain\":1},{\"insert\":\"A\"}]")
  let assert Ok(right) = rich_text_ot.transform(a, b, rich_text_ot.Right)
  right
  |> encoded_delta
  |> expect.to_equal("[{\"insert\":\"A\"}]")
  let assert Ok(composed) = rich_text_ot.compose(a, b)
  rich_text_ot.transform_position(composed, 0, True) |> expect.to_equal(Ok(2))
  let assert Ok(selection) = rich_text_ot.selection(0, 0)
  rich_text_ot.transform_selection(composed, selection, True)
  |> expect.to_equal(Ok(rich_text_ot.Selection(2, 0)))
}

fn replay_fixture(file: String) -> Nil {
  let assert Ok(raw) = simplifile.read(fixture_directory <> "/" <> file)
  let assert Ok(VObject(root)) = json_ot.parse_json(raw)
  let base_json = required(root, "base")
  let deltas = object(required(root, "deltas"))
  let a_json = required(deltas, "a")
  let assert Ok(base) = rich_text_ot.document_from_json(base_json)
  let assert Ok(a) = rich_text_ot.delta_from_json(a_json)
  expect_document(base, required(object(required(root, "normalized")), "base"))
  expect_delta(
    a,
    required(
      object(required(object(required(root, "normalized")), "deltas")),
      "a",
    ),
  )
  let apply = object(required(root, "apply"))
  let assert Ok(applied_a) = rich_text_ot.apply(base, a)
  expect_document(applied_a, required(apply, "a"))
  let inverse = object(required(root, "inverse"))
  let assert Ok(inverse_a) = rich_text_ot.invert(a, base)
  expect_delta(inverse_a, required(inverse, "a"))
  let composed = case get(deltas, "b") {
    Error(_) -> None
    Ok(b_json) -> {
      let assert Ok(b) = rich_text_ot.delta_from_json(b_json)
      let assert Ok(applied_b) = rich_text_ot.apply(base, b)
      expect_document(applied_b, required(apply, "b"))
      let assert Ok(composed) = rich_text_ot.compose(a, b)
      expect_delta(composed, required(root, "compose"))
      let inverse_composed = case rich_text_ot.invert(composed, base) {
        Ok(value) -> value
        Error(error) ->
          panic as { "composed inverse failed: " <> string.inspect(error) }
      }
      expect_delta(inverse_composed, required(inverse, "compose"))
      let transform = object(required(root, "transform"))
      let assert Ok(left) = rich_text_ot.transform(a, b, rich_text_ot.Left)
      expect_delta(left, required(transform, "left"))
      let assert Ok(right) = rich_text_ot.transform(a, b, rich_text_ot.Right)
      expect_delta(right, required(transform, "right"))
      let assert Ok(b_star) = rich_text_ot.transform(b, a, rich_text_ot.Right)
      let assert Ok(after_a_then_b) = rich_text_ot.apply(applied_a, b_star)
      let assert Ok(a_star) = rich_text_ot.transform(a, b, rich_text_ot.Left)
      let assert Ok(after_b_then_a) = rich_text_ot.apply(applied_b, a_star)
      after_a_then_b |> expect.to_equal(after_b_then_a)
      case get(apply, "compose") {
        Ok(expected) -> {
          let assert Ok(applied_composed) = rich_text_ot.apply(base, composed)
          expect_document(applied_composed, expected)
        }
        Error(_) -> Nil
      }
      Some(composed)
    }
  }
  check_cursor_and_selection(root, a, composed)
}

fn expect_document(actual: rich_text_ot.Document, expected: JsonValue) -> Nil {
  let assert Ok(expected) = rich_text_ot.document_from_json(expected)
  actual |> encoded_document |> expect.to_equal(encoded_document(expected))
}

fn expect_delta(actual: rich_text_ot.Delta, expected: JsonValue) -> Nil {
  let assert Ok(expected) = rich_text_ot.delta_from_json(expected)
  actual |> encoded_delta |> expect.to_equal(encoded_delta(expected))
}

fn encoded_document(document: rich_text_ot.Document) -> String {
  rich_text_ot.document_to_json(document) |> json.to_string
}

fn encoded_delta(delta: rich_text_ot.Delta) -> String {
  rich_text_ot.delta_to_json(delta) |> json.to_string
}

fn required(fields: List(#(String, JsonValue)), key: String) -> JsonValue {
  let assert Ok(value) = list.key_find(fields, key)
  value
}

fn get(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(JsonValue, Nil) {
  list.key_find(fields, key)
}

fn object(value: JsonValue) -> List(#(String, JsonValue)) {
  let assert VObject(fields) = value
  fields
}

fn check_cursor_and_selection(
  root: List(#(String, JsonValue)),
  a: rich_text_ot.Delta,
  composed: Option(rich_text_ot.Delta),
) -> Nil {
  let cursor = object(required(root, "cursor"))
  let cursor_delta = through_delta(required(cursor, "through"), a, composed)
  rich_text_ot.transform_position(
    cursor_delta,
    integer(required(cursor, "index")),
    boolean(required(cursor, "isOwnOp")),
  )
  |> expect.to_equal(Ok(integer(required(cursor, "result"))))

  let selection = object(required(root, "selection"))
  let selection_delta =
    through_delta(required(selection, "through"), a, composed)
  let assert Ok(input) =
    rich_text_ot.selection(
      integer(required(selection, "index")),
      integer(required(selection, "length")),
    )
  let result = object(required(selection, "result"))
  rich_text_ot.transform_selection(
    selection_delta,
    input,
    boolean(required(selection, "isOwnOp")),
  )
  |> expect.to_equal(
    Ok(rich_text_ot.Selection(
      integer(required(result, "index")),
      integer(required(result, "length")),
    )),
  )
}

fn through_delta(
  through: JsonValue,
  a: rich_text_ot.Delta,
  composed: Option(rich_text_ot.Delta),
) -> rich_text_ot.Delta {
  case through {
    json_ot.VString("a") -> a
    json_ot.VString("compose") -> {
      let assert Some(delta) = composed
      delta
    }
    json_ot.VNull
    | json_ot.VBool(_)
    | json_ot.VNumber(_)
    | json_ot.VString(_)
    | json_ot.VArray(_)
    | json_ot.VObject(_) -> panic as "unknown fixture delta"
  }
}

fn integer(value: JsonValue) -> Int {
  let assert json_ot.VNumber(json_ot.NInt(value)) = value
  value
}

fn boolean(value: JsonValue) -> Bool {
  let assert json_ot.VBool(value) = value
  value
}
