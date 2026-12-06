import test_support/expect
import watershed/json_ot.{
  type JsonValue, Index, Key, NInt, VNumber, VObject, VString,
}

fn parse(raw: String) -> JsonValue {
  let assert Ok(value) = json_ot.parse_json(raw)
  value
}

fn apply_ok(document: JsonValue, operation: json_ot.Operation) -> JsonValue {
  let assert Ok(result) = json_ot.apply(document, operation)
  result
}

pub fn cross_runtime_decoded_object_key_order_test() -> Nil {
  parse("{\"\u{10000}\":\"astral\",\"\u{e000}\":\"bmp\",\"a\":\"ascii\"}")
  |> expect.to_equal(
    VObject([
      #("a", VString("ascii")),
      #("\u{e000}", VString("bmp")),
      #("\u{10000}", VString("astral")),
    ]),
  )
}

pub fn cross_runtime_inserted_object_key_order_test() -> Nil {
  apply_ok(VObject([]), [
    json_ot.object_insert([Key("\u{10000}")], VString("astral")),
    json_ot.object_insert([Key("\u{e000}")], VString("bmp")),
    json_ot.object_insert([Key("a")], VString("ascii")),
  ])
  |> expect.to_equal(
    VObject([
      #("a", VString("ascii")),
      #("\u{e000}", VString("bmp")),
      #("\u{10000}", VString("astral")),
    ]),
  )
}

// ── number ──────────────────────────────────────────────────────────────────

pub fn number_add_at_root_test() -> Nil {
  json_ot.apply(VNumber(NInt(1)), [json_ot.number_add([], NInt(2))])
  |> expect.to_equal(Ok(VNumber(NInt(3))))
}

pub fn number_add_in_list_test() -> Nil {
  apply_ok(parse("[1]"), [json_ot.number_add([Index(0)], NInt(2))])
  |> expect.to_equal(parse("[3]"))
}

pub fn number_add_wrong_type_errors_test() -> Nil {
  case json_ot.apply(VString("a"), [json_ot.number_add([], NInt(1))]) {
    Error(json_ot.BadValue(_)) -> Nil
    Error(json_ot.BadPath(_)) | Error(json_ot.UnknownSubtype(_)) | Ok(_) ->
      panic as "expected BadValue"
  }
}

// ── object ──────────────────────────────────────────────────────────────────

pub fn object_insert_test() -> Nil {
  apply_ok(parse("{\"x\":\"a\"}"), [
    json_ot.object_insert([Key("y")], VString("b")),
  ])
  |> expect.to_equal(parse("{\"x\":\"a\",\"y\":\"b\"}"))
}

pub fn object_delete_test() -> Nil {
  apply_ok(parse("{\"x\":\"a\"}"), [
    json_ot.object_delete([Key("x")], VString("a")),
  ])
  |> expect.to_equal(parse("{}"))
}

pub fn object_replace_test() -> Nil {
  apply_ok(parse("{\"x\":\"a\"}"), [
    json_ot.object_replace([Key("x")], VString("a"), VString("b")),
  ])
  |> expect.to_equal(parse("{\"x\":\"b\"}"))
}

pub fn nested_object_edit_test() -> Nil {
  apply_ok(parse("{\"a\":{\"b\":1}}"), [
    json_ot.number_add([Key("a"), Key("b")], NInt(4)),
  ])
  |> expect.to_equal(parse("{\"a\":{\"b\":5}}"))
}

// ── list ────────────────────────────────────────────────────────────────────

pub fn list_insert_front_test() -> Nil {
  apply_ok(parse("[\"b\",\"c\"]"), [
    json_ot.list_insert([Index(0)], VString("a")),
  ])
  |> expect.to_equal(parse("[\"a\",\"b\",\"c\"]"))
}

pub fn list_insert_middle_test() -> Nil {
  apply_ok(parse("[\"a\",\"c\"]"), [
    json_ot.list_insert([Index(1)], VString("b")),
  ])
  |> expect.to_equal(parse("[\"a\",\"b\",\"c\"]"))
}

pub fn list_insert_end_test() -> Nil {
  apply_ok(parse("[\"a\",\"b\"]"), [
    json_ot.list_insert([Index(2)], VString("c")),
  ])
  |> expect.to_equal(parse("[\"a\",\"b\",\"c\"]"))
}

pub fn list_delete_test() -> Nil {
  apply_ok(parse("[\"a\",\"b\",\"c\"]"), [
    json_ot.list_delete([Index(1)], VString("b")),
  ])
  |> expect.to_equal(parse("[\"a\",\"c\"]"))
}

pub fn list_replace_test() -> Nil {
  apply_ok(parse("[\"a\",\"x\",\"b\"]"), [
    json_ot.list_replace([Index(1)], VString("x"), VString("y")),
  ])
  |> expect.to_equal(parse("[\"a\",\"y\",\"b\"]"))
}

pub fn list_move_backward_test() -> Nil {
  apply_ok(parse("[\"b\",\"a\",\"c\"]"), [json_ot.list_move([Index(1)], 0)])
  |> expect.to_equal(parse("[\"a\",\"b\",\"c\"]"))
}

pub fn list_move_forward_test() -> Nil {
  apply_ok(parse("[\"b\",\"a\",\"c\"]"), [json_ot.list_move([Index(0)], 1)])
  |> expect.to_equal(parse("[\"a\",\"b\",\"c\"]"))
}

pub fn multi_component_operation_test() -> Nil {
  apply_ok(parse("{\"x\":1}"), [
    json_ot.number_add([Key("x")], NInt(2)),
    json_ot.object_insert([Key("y")], VString("hi")),
  ])
  |> expect.to_equal(parse("{\"x\":3,\"y\":\"hi\"}"))
}

pub fn object_keys_are_sorted_test() -> Nil {
  // Insertion order differs from sorted order; equality must be canonical.
  let a =
    apply_ok(parse("{}"), [
      json_ot.object_insert([Key("z")], VNumber(NInt(1))),
      json_ot.object_insert([Key("a")], VNumber(NInt(2))),
    ])
  let assert VObject([#("a", _), #("z", _)]) = a
  Nil
}
