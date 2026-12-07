import gleam/json
import gleam/list
import gleam/option.{None, Some}
import test_support/expect
import watershed/json_ot.{
  type JsonValue, Index, Key, NInt, VNumber, VObject, VString,
}
import watershed/json_ot_kernel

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

pub fn number_replace_at_root_test() -> Nil {
  json_ot.apply(VNumber(NInt(1)), [
    json_ot.object_replace([], VNumber(NInt(1)), VNumber(NInt(3))),
  ])
  |> expect.to_equal(Ok(VNumber(NInt(3))))
}

pub fn number_replace_in_list_test() -> Nil {
  apply_ok(parse("[1]"), [
    json_ot.list_replace([Index(0)], VNumber(NInt(1)), VNumber(NInt(3))),
  ])
  |> expect.to_equal(parse("[3]"))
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
    json_ot.object_replace(
      [Key("a"), Key("b")],
      VNumber(NInt(1)),
      VNumber(NInt(5)),
    ),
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
    json_ot.object_replace([Key("x")], VNumber(NInt(1)), VNumber(NInt(3))),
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

pub fn issue32_rejects_numeric_add_before_apply_test() -> Nil {
  list.each([json_ot.NInt(0), json_ot.NInt(1), json_ot.NFloat(1.0)], fn(delta) {
    let component =
      json_ot.Component(
        ..json_ot.object_insert([], VNumber(NInt(0))),
        object_insert: None,
        na: Some(delta),
      )
    let _ =
      json_ot.apply(VNumber(json_ot.NFloat(1.0e16)), [component])
      |> expect.to_be_error()
    Nil
  })
}

pub fn issue32_rejects_numeric_add_in_identity_transform_test() -> Nil {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([], VNumber(NInt(0))),
      object_insert: None,
      na: Some(NInt(0)),
    )
  let _ =
    json_ot.transform([component], [], json_ot.Lft)
    |> expect.to_be_error()
  let _ =
    json_ot.transform([], [component], json_ot.Rgt)
    |> expect.to_be_error()
  Nil
}

pub fn issue32_rejects_unsupported_and_mixed_wire_components_test() -> Nil {
  list.each(
    [
      "[{\"p\":[],\"na\":0}]",
      "[{\"p\":[],\"na\":1.0}]",
      "[{\"p\":[],\"oi\":5,\"na\":1}]",
      "[{\"p\":[0],\"li\":\"x\",\"lm\":0}]",
      "[{\"p\":[\"x\"],\"oi\":5,\"li\":6}]",
    ],
    fn(raw) {
      let _ =
        json.parse(raw, json_ot.operation_decoder())
        |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue32_rejects_mixed_direct_components_test() -> Nil {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([Key("x")], VNumber(NInt(5))),
      list_insert: Some(VNumber(NInt(6))),
    )
  let _ = json_ot.apply(VObject([]), [component]) |> expect.to_be_error()
  let _ =
    json_ot.transform([component], [], json_ot.Lft)
    |> expect.to_be_error()
  Nil
}

pub fn issue32_rejects_list_insert_outside_bounds_test() -> Nil {
  list.each([-1, 2], fn(index) {
    let _ =
      json_ot.apply(parse("[\"a\"]"), [
        json_ot.list_insert([Index(index)], VString("x")),
      ])
      |> expect.to_be_error()
    Nil
  })
}

pub fn issue32_rejects_list_move_outside_bounds_test() -> Nil {
  list.each([#(0, -1), #(0, 2), #(2, 2), #(-1, -1)], fn(indices) {
    let _ =
      json_ot.apply(parse("[\"a\",\"b\"]"), [
        json_ot.list_move([Index(indices.0)], indices.1),
      ])
      |> expect.to_be_error()
    Nil
  })
}

pub fn issue32_rejects_root_preimage_mismatch_test() -> Nil {
  list.each(
    [
      json_ot.object_delete([], VString("wrong")),
      json_ot.object_replace([], VString("wrong"), VString("new")),
    ],
    fn(component) {
      let _ =
        json_ot.apply(VString("actual"), [component])
        |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue32_rejects_object_preimage_mismatch_test() -> Nil {
  list.each(
    [
      json_ot.object_delete([Key("x")], VString("wrong")),
      json_ot.object_replace([Key("x")], VString("wrong"), VString("new")),
    ],
    fn(component) {
      let _ =
        json_ot.apply(parse("{\"x\":\"actual\"}"), [component])
        |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue32_rejects_list_preimage_mismatch_test() -> Nil {
  list.each(
    [
      json_ot.list_delete([Index(0)], VString("wrong")),
      json_ot.list_replace([Index(0)], VString("wrong"), VString("new")),
    ],
    fn(component) {
      let _ =
        json_ot.apply(parse("[\"actual\"]"), [component])
        |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue32_rejects_numeric_add_before_invert_or_compose_test() -> Nil {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([], VNumber(NInt(0))),
      object_insert: None,
      na: Some(NInt(0)),
    )
  json_ot.invert([component])
  |> expect.to_equal(Error(json_ot.UnsupportedInstruction("na")))
  json_ot_kernel.invert([component])
  |> expect.to_equal(
    Error(json_ot_kernel.OtFailure(json_ot.UnsupportedInstruction("na"))),
  )
  json_ot_kernel.compose([], [component])
  |> expect.to_equal(
    Error(json_ot_kernel.OtFailure(json_ot.UnsupportedInstruction("na"))),
  )
  json_ot_kernel.compose([component], [])
  |> expect.to_equal(
    Error(json_ot_kernel.OtFailure(json_ot.UnsupportedInstruction("na"))),
  )
}

pub fn issue32_rejects_missing_object_preimage_test() -> Nil {
  let _ =
    json_ot.apply(VObject([]), [
      json_ot.object_delete([Key("missing")], json_ot.VNull),
    ])
    |> expect.to_be_error()
  let _ =
    json_ot.apply(VObject([]), [
      json_ot.object_replace([Key("missing")], json_ot.VNull, VString("new")),
    ])
    |> expect.to_be_error()
  Nil
}

pub fn issue32_null_and_numeric_preimages_round_trip_test() -> Nil {
  let document =
    VObject([#("n", VNumber(json_ot.NFloat(1.5))), #("null", json_ot.VNull)])
  let operation = [
    json_ot.object_replace(
      [Key("n")],
      VNumber(json_ot.NFloat(1.5)),
      VNumber(NInt(2)),
    ),
    json_ot.object_delete([Key("null")], json_ot.VNull),
  ]
  let edited = json_ot.apply(document, operation) |> expect.to_be_ok()
  let inverse = json_ot.invert(operation) |> expect.to_be_ok()
  json_ot.apply(edited, inverse) |> expect.to_equal(Ok(document))
}

pub fn issue32_fix1_integral_float_preimage_survives_wire_round_trip_test() -> Nil {
  let document = VNumber(json_ot.NFloat(1.0))
  let operation = [json_ot.object_replace([], document, VNumber(NInt(2)))]
  let encoded = json_ot.operation_to_json(operation) |> json.to_string
  let decoded =
    json.parse(encoded, json_ot.operation_decoder()) |> expect.to_be_ok()
  json_ot.apply(document, decoded) |> expect.to_equal(Ok(VNumber(NInt(2))))
}

pub fn issue32_fix1_nested_numeric_preimages_survive_wire_round_trip_test() -> Nil {
  let before =
    VObject([
      #(
        "array",
        json_ot.VArray([
          VNumber(json_ot.NFloat(1.0)),
          VNumber(json_ot.NFloat(1.5)),
        ]),
      ),
    ])
  let after = VObject([#("array", json_ot.VArray([VNumber(NInt(2))]))])
  list.each(
    [
      #(before, [json_ot.object_replace([], before, after)], after),
      #(
        VObject([#("value", before)]),
        [json_ot.object_replace([Key("value")], before, after)],
        VObject([#("value", after)]),
      ),
      #(
        json_ot.VArray([before]),
        [json_ot.list_replace([Index(0)], before, after)],
        json_ot.VArray([after]),
      ),
    ],
    fn(test_case) {
      let #(document, operation, expected) = test_case
      let decoded =
        operation
        |> json_ot.operation_to_json
        |> json.to_string
        |> json.parse(json_ot.operation_decoder())
        |> expect.to_be_ok()
      json_ot.apply(document, decoded) |> expect.to_equal(Ok(expected))
    },
  )
}

pub fn issue32_fix2_exact_wide_float_preimages_match_peer_integers_test() -> Nil {
  list.each(
    [
      #(json_ot.NFloat(9_007_199_254_740_992.0), NInt(9_007_199_254_740_992)),
      #(json_ot.NFloat(-9_007_199_254_740_992.0), NInt(-9_007_199_254_740_992)),
      #(json_ot.NFloat(9_007_199_254_740_994.0), NInt(9_007_199_254_740_994)),
    ],
    fn(pair) {
      let #(retained, peer) = pair
      let document = VObject([#("values", json_ot.VArray([VNumber(retained)]))])
      let preimage = VObject([#("values", json_ot.VArray([VNumber(peer)]))])
      let operation = [
        json_ot.object_replace([], preimage, VString("replaced")),
      ]
      let decoded =
        operation
        |> json_ot.operation_to_json
        |> json.to_string
        |> json.parse(json_ot.operation_decoder())
        |> expect.to_be_ok()
      json_ot.apply(document, decoded)
      |> expect.to_equal(Ok(VString("replaced")))
    },
  )
}

@target(erlang)
pub fn issue32_fix2_distinct_wide_integers_do_not_match_float_preimages_test() -> Nil {
  list.each(
    [
      #(NInt(9_007_199_254_740_993), json_ot.NFloat(9_007_199_254_740_992.0)),
      #(json_ot.NFloat(9_007_199_254_740_992.0), NInt(9_007_199_254_740_993)),
      #(NInt(9_007_199_254_740_993), NInt(9_007_199_254_740_992)),
      #(NInt(-9_007_199_254_740_993), json_ot.NFloat(-9_007_199_254_740_992.0)),
    ],
    fn(pair) {
      let #(retained, peer) = pair
      let operation = [
        json_ot.object_replace([], VNumber(peer), VString("wrong")),
      ]
      let _ =
        json_ot.apply(VNumber(retained), operation) |> expect.to_be_error()
      Nil
    },
  )
}
