import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import simplifile
import test_support/expect
import watershed/json_ot
import watershed/tree/compile_work
import watershed/tree/schema
import watershed/tree/schema_builder as builder

type Outline {
  Outline(label: String, children: List(Outline))
}

fn outline() -> builder.Node(Outline) {
  let f = builder.factory("com.example.typed")
  builder.recursive(f, "Outline", fn(self) {
    builder.template_object2(
      f,
      "Outline",
      Outline,
      builder.template_field(
        builder.required("label", builder.string(), fn(v: Outline) { v.label }),
      ),
      builder.template_required(
        "children",
        builder.template_array(f, "Children", self),
        fn(v: Outline) { v.children },
      ),
    )
  })
}

fn round_trip(node: builder.Node(a), value: a) -> Nil {
  let assert Ok(compiled) = node |> builder.root |> builder.compile
  let assert Ok(encoded) = builder.encode(compiled, value)
  builder.decode(compiled, encoded) |> expect.to_equal(Ok(value))
}

pub fn typed_recursive_round_trip_test() {
  round_trip(
    outline(),
    Outline("root", [Outline("left", []), Outline("right", [])]),
  )
  let deep =
    list.repeat(Nil, 100)
    |> list.fold(Outline("leaf", []), fn(child, _) {
      Outline("parent", [child])
    })
  round_trip(outline(), deep)
  round_trip(outline(), Outline("wide", list.repeat(Outline("leaf", []), 100)))
}

type MutualA {
  MutualA(next: Option(MutualB))
}

type MutualB {
  MutualB(next: Option(MutualA))
}

fn mutual_a() -> builder.Node(MutualA) {
  let f = builder.factory("com.example.typed")
  builder.recursive(f, "MutualA", fn(self) {
    let b =
      builder.template_object1(
        f,
        "MutualB",
        MutualB,
        builder.template_optional("next", self, fn(v: MutualB) { v.next }),
      )
    builder.template_object1(
      f,
      "MutualA",
      MutualA,
      builder.template_optional("next", b, fn(v: MutualA) { v.next }),
    )
  })
}

fn mutual_b() -> builder.Node(MutualB) {
  let f = builder.factory("com.example.typed")
  builder.recursive(f, "MutualB", fn(self) {
    let a =
      builder.template_object1(
        f,
        "MutualA",
        MutualA,
        builder.template_optional("next", self, fn(v: MutualA) { v.next }),
      )
    builder.template_object1(
      f,
      "MutualB",
      MutualB,
      builder.template_optional("next", a, fn(v: MutualB) { v.next }),
    )
  })
}

pub fn typed_recursive_mutual_test() {
  round_trip(mutual_a(), MutualA(Some(MutualB(Some(MutualA(None))))))
  round_trip(mutual_b(), MutualB(Some(MutualA(Some(MutualB(None))))))
}

type Child {
  Null
  Node(OptionalNode)
}

type OptionalNode {
  OptionalNode(child: Option(Child))
}

fn optional_node() -> builder.Node(OptionalNode) {
  let f = builder.factory("com.example.typed")
  builder.recursive(f, "OptionalNode", fn(self) {
    let child =
      builder.template_union([
        builder.template_variant(
          builder.template(builder.null()),
          fn(_) { Null },
          fn(v) {
            case v {
              Null -> Some(Nil)
              Node(_) -> None
            }
          },
        ),
        builder.template_variant(self, Node, fn(v) {
          case v {
            Node(child) -> Some(child)
            Null -> None
          }
        }),
      ])
    builder.template_object1(
      f,
      "OptionalNode",
      OptionalNode,
      builder.template_optional("child", child, fn(v: OptionalNode) { v.child }),
    )
  })
}

pub fn typed_recursive_optional_null_test() {
  [
    OptionalNode(None),
    OptionalNode(Some(Null)),
    OptionalNode(Some(Node(OptionalNode(None)))),
  ]
  |> list.each(fn(value) { round_trip(optional_node(), value) })
}

type Catalogue {
  Catalogue(label: String, entries: Dict(String, Catalogue))
}

fn catalogue_entries(
  self: builder.Template(Catalogue, Catalogue),
) -> builder.Template(Catalogue, Dict(String, Catalogue)) {
  builder.template_map(builder.factory("com.example.typed"), "Entries", self)
}

pub fn typed_recursive_finite_map_and_bound_child_work_test() {
  let counter = compile_work.new()
  let f = builder.factory("com.example.typed")
  let node =
    builder.recursive(f, "Catalogue", fn(self) {
      compile_work.increment(counter)
      let label =
        builder.template_field(
          builder.required("label", builder.string(), fn(v: Catalogue) {
            v.label
          }),
        )
      let entries =
        builder.template_required(
          "entries",
          catalogue_entries(self),
          fn(v: Catalogue) { v.entries },
        )
      builder.template_object(
        f,
        "Catalogue",
        [
          builder.template_property(label),
          builder.template_property(entries),
        ],
        fn(reader) {
          use label <- result.try(builder.template_read_property(reader, label))
          use entries <- result.try(builder.template_read_property(
            reader,
            entries,
          ))
          Ok(Catalogue(label, entries))
        },
      )
    })
  compile_work.value(counter) |> expect.to_equal(1)
  let assert Ok(compiled) = node |> builder.root |> builder.compile
  let entries = builder.bind(node, catalogue_entries)
  let assert Ok(codec) =
    builder.compile_field(builder.context(compiled), builder.root(entries))
  let leaf = Catalogue("leaf", dict.new())
  let values =
    dict.from_list([
      #("right", leaf),
      #("left", Catalogue("inner", dict.from_list([#("nested", leaf)]))),
    ])
  let value = Catalogue("root", values)
  list.repeat(Nil, 8)
  |> list.each(fn(_) {
    let assert Ok(encoded) = builder.encode(compiled, value)
    builder.decode(compiled, encoded) |> expect.to_equal(Ok(value))
    let assert Ok(encoded) = builder.encode_field(codec, values)
    builder.decode_field(codec, encoded) |> expect.to_equal(Ok(values))
    // The bound map is also a complete standalone declaration.
    round_trip(entries, values)
  })
  compile_work.value(counter) |> expect.to_equal(1)
}

pub fn typed_recursive_invalid_resolution_test() {
  let f = builder.factory("com.example")
  let invalid: List(builder.Node(Nil)) = [
    builder.recursive(f, "Expected", fn(_) {
      builder.template(builder.object0(f, "Other"))
    }),
    builder.recursive(f, "Expected", fn(self) { self }),
    builder.recursive(f, "Expected", fn(_) { builder.template(builder.null()) }),
    builder.recursive(f, "Expected", fn(_) {
      builder.template(
        builder.union([
          builder.variant(builder.object0(f, "Expected"), fn(v) { v }, Some),
          builder.variant(builder.object0(f, "Other"), fn(v) { v }, Some),
        ]),
      )
    }),
    builder.recursive(f, "Expected", fn(_) {
      builder.template_union([
        builder.template_variant(
          builder.template(builder.object0(f, "Expected")),
          fn(v) { v },
          Some,
        ),
      ])
    }),
    builder.recursive(f, "Expected", fn(_) {
      builder.template(builder.object0(builder.factory(""), "Expected"))
    }),
    builder.recursive(f, "", fn(_) { builder.template(builder.object0(f, "")) }),
  ]
  invalid
  |> list.each(fn(node) {
    node |> builder.root |> builder.compile |> expect.to_be_error
    Nil
  })
}

pub fn typed_recursive_invalid_declaration_runs_once_before_compile_test() {
  let counter = compile_work.new()
  let f = builder.factory("com.example")
  let node =
    builder.recursive(f, "Duplicate", fn(_) {
      compile_work.increment(counter)
      let label =
        builder.template_field(
          builder.required("label", builder.string(), fn(_: Nil) { "" }),
        )
      builder.template_object2(f, "Duplicate", fn(_, _) { Nil }, label, label)
    })
  compile_work.value(counter) |> expect.to_equal(1)
  let root = builder.root(node)
  list.repeat(Nil, 3)
  |> list.each(fn(_) {
    builder.compile(root) |> expect.to_be_error
    Nil
  })
  compile_work.value(counter) |> expect.to_equal(1)
}

type CapturedSelf {
  CapturedSelf(next: Option(CapturedSelf))
}

pub fn typed_recursive_rejects_foreign_self_capture_at_compile_test() {
  let f = builder.factory("com.example")
  ["Inner", "Outer"]
  |> list.each(fn(inner_name) {
    let node =
      builder.recursive(f, "Outer", fn(outer_self) {
        let inner =
          builder.recursive(f, inner_name, fn(_) {
            builder.template_object1(
              f,
              inner_name,
              CapturedSelf,
              builder.template_optional("next", outer_self, fn(v: CapturedSelf) {
                v.next
              }),
            )
          })
        builder.template_object1(
          f,
          "Outer",
          CapturedSelf,
          builder.template_optional(
            "next",
            builder.template(inner),
            fn(v: CapturedSelf) { v.next },
          ),
        )
      })
    let assert Error(_) = node |> builder.root |> builder.compile
    Nil
  })
}

pub fn typed_recursive_bind_rejects_foreign_self_capture_at_compile_test() {
  let f = builder.factory("com.example")
  let node =
    builder.recursive(f, "Outer", fn(outer_self) {
      let inner =
        builder.recursive(f, "Inner", fn(inner_self) {
          builder.template_object1(
            f,
            "Inner",
            CapturedSelf,
            builder.template_optional("next", inner_self, fn(v: CapturedSelf) {
              v.next
            }),
          )
        })
      let wrong = builder.bind(inner, fn(_) { outer_self })
      builder.template_object1(
        f,
        "Outer",
        CapturedSelf,
        builder.template_optional(
          "next",
          builder.template(wrong),
          fn(v: CapturedSelf) { v.next },
        ),
      )
    })
  let assert Error(_) = node |> builder.root |> builder.compile
  Nil
}

pub fn typed_recursive_conflicting_definitions_test() {
  let f = builder.factory("com.example")
  let first =
    builder.recursive(f, "Same", fn(_) {
      builder.template(builder.object0(f, "Same"))
    })
  let second =
    builder.recursive(f, "Same", fn(_) {
      builder.template(builder.object1(
        f,
        "Same",
        fn(_) { Nil },
        builder.required("label", builder.string(), fn(_) { "" }),
      ))
    })
  let parent =
    builder.object2(
      f,
      "Parent",
      fn(_, _) { Nil },
      builder.required("first", first, fn(_) { Nil }),
      builder.required("second", second, fn(_) { Nil }),
    )
  let assert Error(_) = parent |> builder.root |> builder.compile
  Nil
}

pub fn typed_recursive_repeated_container_conflicts_test() {
  let f = builder.factory("com.example")
  let empty = builder.object0(f, "Target")
  let nonempty =
    builder.object1(
      f,
      "Target",
      fn(_) { Nil },
      builder.required("label", builder.string(), fn(_) { "" }),
    )
  let wrap = fn(child) {
    builder.object1(
      f,
      "Wrapper",
      fn(_) { Nil },
      builder.required("child", child, fn(_) { Nil }),
    )
  }
  let recursive_empty =
    builder.recursive(f, "Wrapper", fn(_) { builder.template(wrap(empty)) })
  let recursive_nonempty =
    builder.recursive(f, "Wrapper", fn(_) { builder.template(wrap(nonempty)) })
  [
    #(wrap(empty), wrap(nonempty)),
    #(wrap(empty), recursive_nonempty),
    #(recursive_empty, wrap(nonempty)),
    #(recursive_empty, recursive_nonempty),
  ]
  |> list.each(fn(pair) {
    let parent =
      builder.object2(
        f,
        "Parent",
        fn(_, _) { Nil },
        builder.required("first", pair.0, fn(_) { Nil }),
        builder.required("second", pair.1, fn(_) { Nil }),
      )
    let assert Error(_) = parent |> builder.root |> builder.compile
    Nil
  })
}

fn required_cycle() -> builder.Node(Nil) {
  let f = builder.factory("com.example")
  builder.recursive(f, "Cycle", fn(self) {
    builder.template_object1(
      f,
      "Cycle",
      fn(_) { Nil },
      builder.template_required("child", self, fn(_) { Nil }),
    )
  })
}

pub fn typed_recursive_required_cycle_follows_parser_test() {
  let native =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{\"com.example.Cycle\":{\"kind\":{\"object\":{\"child\":{\"kind\":\"Value\",\"types\":[\"com.example.Cycle\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"com.example.Cycle\"]}}",
    )
  case native, required_cycle() |> builder.root |> builder.compile {
    Ok(expected), Ok(compiled) ->
      schema.stored_to_json(builder.stored(compiled))
      |> json.to_string
      |> expect.to_equal(schema.stored_to_json(expected) |> json.to_string)
    Error(_), Error(_) -> Nil
    _, _ ->
      "Required cycle differs from native schema validation"
      |> expect.to_equal("Required cycle follows native schema validation")
  }
}

pub fn typed_recursive_pinned_schemas_test() {
  let row = {
    use id <- decode.field("id", decode.string)
    use value <- decode.field("schema", json_ot.decoder())
    decode.success(#(id, value))
  }
  let envelope = {
    use rows <- decode.field("schemas", decode.list(row))
    decode.success(rows)
  }
  let assert Ok(raw) =
    simplifile.read("test/fixtures/shared_tree/typed-api-authoring.json")
  let assert Ok(rows) = json.parse(raw, envelope)
  [
    #("recursive-outline", schema_of(outline())),
    #("mutual-recursion", schema_of(mutual_a())),
    #("optional-recursive-null", schema_of(optional_node())),
  ]
  |> list.each(fn(entry) {
    let assert Ok(persisted) = list.key_find(rows, entry.0)
    let assert Ok(expected) =
      schema.stored_from_json(json_ot.to_json(persisted))
    entry.1
    |> schema.stored_to_json
    |> json.to_string
    |> expect.to_equal(expected |> schema.stored_to_json |> json.to_string)
  })
}

fn schema_of(node: builder.Node(a)) -> schema.StoredSchema {
  let assert Ok(compiled) = node |> builder.root |> builder.compile
  builder.stored(compiled)
}
