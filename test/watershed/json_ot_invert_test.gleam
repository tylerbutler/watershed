//// Rung 6: rollback support. `invert(operation)` must produce an operation
//// that, applied to `apply(document, operation)`, restores the original
//// `document`. Deletes carry their pre-image (`od`/`ld`), so invert needs no
//// external snapshot — the property that lets the runtime roll a nacked
//// optimistic operation back to its prior state.

import test_support/expect
import watershed/json_ot.{
  type JsonValue, Index, Key, NInt, VArray, VNumber, VString,
}

fn parse(raw: String) -> JsonValue {
  let assert Ok(value) = json_ot.parse_json(raw)
  value
}

/// `apply(apply(document, operation), invert(operation)) == document`.
fn round_trips(document: JsonValue, operation: json_ot.Operation) -> Nil {
  let assert Ok(edited) = json_ot.apply(document, operation)
  let inverse = json_ot.invert(operation) |> expect.to_be_ok()
  json_ot.apply(edited, inverse)
  |> expect.to_equal(Ok(document))
}

pub fn number_replace_round_trips_test() -> Nil {
  round_trips(VNumber(NInt(5)), [
    json_ot.object_replace([], VNumber(NInt(5)), VNumber(NInt(8))),
  ])
}

pub fn object_insert_round_trips_test() -> Nil {
  round_trips(parse("{\"x\":1}"), [
    json_ot.object_insert([Key("y")], VString("b")),
  ])
}

pub fn object_delete_round_trips_test() -> Nil {
  round_trips(parse("{\"x\":1,\"y\":\"b\"}"), [
    json_ot.object_delete([Key("y")], VString("b")),
  ])
}

pub fn object_replace_round_trips_test() -> Nil {
  round_trips(parse("{\"x\":\"old\"}"), [
    json_ot.object_replace([Key("x")], VString("old"), VString("new")),
  ])
}

pub fn list_insert_round_trips_test() -> Nil {
  round_trips(parse("[1,2,3]"), [
    json_ot.list_insert([Index(1)], VNumber(NInt(9))),
  ])
}

pub fn list_delete_round_trips_test() -> Nil {
  round_trips(parse("[1,2,3]"), [
    json_ot.list_delete([Index(1)], VNumber(NInt(2))),
  ])
}

pub fn list_move_round_trips_test() -> Nil {
  round_trips(parse("[\"a\",\"b\",\"c\",\"d\"]"), [
    json_ot.list_move([Index(0)], 2),
  ])
}

pub fn multi_component_round_trips_test() -> Nil {
  round_trips(parse("{\"n\":1,\"list\":[10,20]}"), [
    json_ot.object_replace([Key("n")], VNumber(NInt(1)), VNumber(NInt(5))),
    json_ot.list_insert([Key("list"), Index(0)], VNumber(NInt(5))),
    json_ot.object_insert([Key("tag")], VString("x")),
  ])
}

pub fn nested_object_round_trips_test() -> Nil {
  round_trips(parse("{\"a\":{\"b\":{\"c\":\"z\"}}}"), [
    json_ot.object_replace(
      [Key("a"), Key("b"), Key("c")],
      VString("z"),
      VString("q"),
    ),
  ])
}

pub fn double_invert_is_identity_test() -> Nil {
  let operation = [
    json_ot.object_replace([Key("n")], VNumber(NInt(1)), VNumber(NInt(8))),
    json_ot.list_delete([Key("l"), Index(0)], VArray([])),
  ]
  let inverse = json_ot.invert(operation) |> expect.to_be_ok()
  json_ot.invert(inverse) |> expect.to_equal(Ok(operation))
}
