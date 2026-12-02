import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import test_support/expect
import watershed/channel
import watershed/fluid_ids
import watershed/handle
import watershed/runtime_core
import watershed/tree/identifier_fixture
import watershed/tree/runtime_fixture
import watershed/tree/schema
import watershed/tree/types
import watershed/tree_kernel
import watershed/wire
import watershed/wire/fluid_document
import watershed/wire/fluid_summary

fn stored() -> schema.StoredSchema {
  let assert Ok(stored) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{
        \"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},
        \"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},
        \"com.fluidframework.leaf.boolean\":{\"kind\":{\"leaf\":2}},
        \"com.fluidframework.leaf.null\":{\"kind\":{\"leaf\":4}},
        \"creation.Point\":{\"kind\":{\"object\":{
          \"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}
        }}},
        \"creation.Root\":{\"kind\":{\"object\":{
          \"title\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.string\"]},
          \"enabled\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.boolean\"]},
          \"marker\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.null\"]},
          \"note\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]},
          \"point\":{\"kind\":\"Value\",\"types\":[\"creation.Point\"]}
        }}}
      },\"root\":{\"kind\":\"Value\",\"types\":[\"creation.Root\"]}}",
    )
  stored
}

fn root() -> types.TreeValue {
  types.ObjectValue("creation.Root", [
    #("title", types.StringValue("Native")),
    #("enabled", types.BooleanValue(True)),
    #("marker", types.NullValue),
    #(
      "point",
      types.ObjectValue("creation.Point", [
        #("x", types.NumberValue(42.0)),
      ]),
    ),
  ])
}

fn identity() -> #(fluid_ids.SessionId, fluid_ids.StableId) {
  let assert Ok(session) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(view) =
    fluid_ids.stable_id("20000000-0000-4000-8000-000000000002")
  #(session, view)
}

fn initial() -> fluid_document.DocumentSummary {
  let #(session, view) = identity()
  let assert Ok(summary) =
    fluid_document.initial_tree(stored(), Some(root()), session, view)
  summary
}

fn graph_layout() -> fluid_document.InitialLayout {
  let assert Ok(note_schema) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{
        \"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}
      },\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}",
    )
  fluid_document.InitialLayout(
    stores: [
      fluid_document.InitialDatastore("B", Some("public")),
      fluid_document.InitialDatastore("C", None),
    ],
    channels: [
      fluid_document.InitialMap("A", "local", [#("local", json.bool(True))]),
      fluid_document.InitialTree(
        "A",
        "note",
        note_schema,
        Some(types.StringValue("independent schema")),
      ),
      fluid_document.InitialMap("B", "child", [
        #("label", json.string("initial child")),
      ]),
      fluid_document.InitialTree("B", "items", stored(), Some(root())),
    ],
    bindings: [
      fluid_document.InitialBinding("A", "root", "other", "B", "root"),
      fluid_document.InitialBinding("B", "root", "child", "B", "child"),
      fluid_document.InitialBinding("B", "root", "tree", "B", "items"),
      fluid_document.InitialBinding("B", "child", "parent", "C", "root"),
      fluid_document.InitialBinding("C", "root", "parent", "B", "root"),
    ],
  )
}

pub fn shared_tree_creation_declared_layout_round_trip_and_edit_test() {
  let #(session, view) = identity()
  let created =
    fluid_document.initial_tree_with_layout(
      stored(),
      Some(root()),
      session,
      view,
      graph_layout(),
    )
    |> expect.to_be_ok()
  fluid_document.aliases(created)
  |> expect.to_equal([#("root", "A"), #("public", "B")])
  let encoded = fluid_document.encode(created) |> expect.to_be_ok()
  let component = blob(encoded, "/.channels/B/.component")
  json.parse(
    json.to_string(component),
    decode.at(["isRootDataStore"], decode.bool),
  )
  |> expect.to_equal(Ok(True))
  let #(reader_session, reader_view) = identity()
  let loaded =
    fluid_document.decode(encoded, None, reader_session, reader_view)
    |> expect.to_be_ok()
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(
      runtime_fixture.connected("reader", [], 0),
      loaded,
    )
  runtime_core.get(core, "A/root", "other")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok(json.to_string(handle.encode_handle("B/root"))))
  runtime_core.get(core, "B/child", "parent")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok(json.to_string(handle.encode_handle("C/root"))))
  runtime_core.get(core, "A/local", "local")
  |> result.map(json.to_string)
  |> expect.to_equal(Ok("true"))
  runtime_core.tree_read(core, "A/note", [])
  |> expect.to_equal(Ok(Some(types.StringValue("independent schema"))))
  runtime_core.tree_read(core, "B/items", ["title"])
  |> expect.to_equal(Ok(Some(types.StringValue("Native"))))
  let assert Ok(#(edited, _, [_])) =
    runtime_core.submit_tree_edits(core, "B/items", [
      types.SetField(["title"], types.StringValue("layout edit")),
    ])
  runtime_core.tree_read(edited, "B/items", ["title"])
  |> expect.to_equal(Ok(Some(types.StringValue("layout edit"))))
  runtime_core.tree_read(edited, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(types.StringValue("Native"))))
}

pub fn shared_tree_creation_layout_rejects_ambiguous_graphs_test() {
  let #(session, view) = identity()
  let good = graph_layout()
  [
    fluid_document.InitialLayout(..good, stores: [
      fluid_document.InitialDatastore("A", None),
    ]),
    fluid_document.InitialLayout(..good, stores: [
      fluid_document.InitialDatastore("B", Some("root")),
    ]),
    fluid_document.InitialLayout(..good, stores: [
      fluid_document.InitialDatastore("B", Some("C")),
      fluid_document.InitialDatastore("C", None),
    ]),
    fluid_document.InitialLayout(..good, channels: [
      fluid_document.InitialMap("B", "root", []),
    ]),
    fluid_document.InitialLayout(..good, stores: [
      fluid_document.InitialDatastore("../B", None),
    ]),
    fluid_document.InitialLayout(..good, stores: [
      fluid_document.InitialDatastore("B", Some("not canonical")),
    ]),
    fluid_document.InitialLayout(..good, channels: [
      fluid_document.InitialMap("B", "child", [
        #("duplicate", json.int(1)),
        #("duplicate", json.int(2)),
      ]),
    ]),
    fluid_document.InitialLayout(..good, channels: [
      fluid_document.InitialMap("B", "child", [
        #("missing", handle.encode_handle("absent/root")),
      ]),
    ]),
    fluid_document.InitialLayout(..good, bindings: [
      fluid_document.InitialBinding("A", "_C", "bad", "B", "root"),
    ]),
    fluid_document.InitialLayout(..good, bindings: [
      fluid_document.InitialBinding("A", "root", "tree", "B", "root"),
    ]),
    fluid_document.InitialLayout(..good, bindings: [
      fluid_document.InitialBinding("A", "root", "missing", "B", "absent"),
    ]),
  ]
  |> list.each(fn(layout) {
    fluid_document.initial_tree_with_layout(
      stored(),
      Some(root()),
      session,
      view,
      layout,
    )
    |> expect.to_be_error()
    Nil
  })
}

pub fn shared_tree_creation_layout_shares_identifier_allocation_test() {
  let #(session, view) = identity()
  let root =
    types.ObjectValue(identifier_fixture.point_type, [
      #("label", types.StringValue("generated")),
    ])
  let created =
    fluid_document.initial_tree_with_layout(
      identifier_fixture.stored(),
      Some(root),
      session,
      view,
      fluid_document.InitialLayout(
        [fluid_document.InitialDatastore("B", Some("public"))],
        [
          fluid_document.InitialTree(
            "B",
            "items",
            identifier_fixture.stored(),
            Some(root),
          ),
        ],
        [],
      ),
    )
    |> expect.to_be_ok()
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(
      runtime_fixture.connected("reader", [], 0),
      created,
    )
  let assert Ok(Some(types.StringValue(first))) =
    runtime_core.tree_read(core, "A/_C", ["id"])
  let assert Ok(Some(types.StringValue(second))) =
    runtime_core.tree_read(core, "B/items", ["id"])
  let #(expected, first_id) =
    fluid_ids.new(session) |> fluid_ids.generate |> expect.to_be_ok()
  let #(expected, second_id) = fluid_ids.generate(expected) |> expect.to_be_ok()
  fluid_ids.decompress(expected, first_id)
  |> result.map(fluid_ids.stable_id_to_string)
  |> expect.to_equal(Ok(first))
  fluid_ids.decompress(expected, second_id)
  |> result.map(fluid_ids.stable_id_to_string)
  |> expect.to_equal(Ok(second))
  { first == second } |> expect.to_be_false()
  fluid_document.compressor(created) |> expect.to_equal(Some(expected))
}

pub fn shared_tree_creation_materializes_identifier_defaults_in_pinned_order_test() {
  let #(session, view) = identity()
  let initial =
    identifier_fixture.full_root(
      types.ObjectValue(identifier_fixture.point_type, [
        #("label", types.StringValue("child")),
      ]),
      [
        types.ObjectValue(identifier_fixture.point_type, [
          #("label", types.StringValue("point")),
        ]),
        types.ObjectValue(identifier_fixture.pair_type, [
          #("label", types.StringValue("pair")),
          #("pairOnly", types.StringValue("pair")),
        ]),
      ],
      [],
      [],
    )
  let assert Ok(created) =
    fluid_document.initial_tree(
      identifier_fixture.full_stored(),
      Some(initial),
      session,
      view,
    )
  let assert Some(compressor) = fluid_document.compressor(created)
  let assert Ok(#(expected, first)) =
    fluid_ids.new(session) |> fluid_ids.generate
  let assert Ok(first) = fluid_ids.decompress(expected, first)
  let assert Ok(#(expected, second)) = fluid_ids.generate(expected)
  let assert Ok(second) = fluid_ids.decompress(expected, second)
  let assert Ok(#(expected, third)) = fluid_ids.generate(expected)
  let assert Ok(third) = fluid_ids.decompress(expected, third)
  let assert Ok(#(expected, fourth)) = fluid_ids.generate(expected)
  let assert Ok(fourth) = fluid_ids.decompress(expected, fourth)
  compressor |> expect.to_equal(expected)

  let assert Ok(encoded) = fluid_document.encode(created)
  let assert Ok(reader_session) =
    fluid_ids.session_id("30000000-0000-4000-8000-000000000003")
  let assert Ok(reader_view) =
    fluid_ids.stable_id("40000000-0000-4000-8000-000000000004")
  let assert Ok(loaded) =
    fluid_document.decode(encoded, None, reader_session, reader_view)
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(
      runtime_fixture.connected("reader", [], 0),
      loaded,
    )
  let assert Some(reader_compressor) = fluid_document.compressor(loaded)
  let assert Ok(#(reader_compressor, expected_revision)) =
    fluid_ids.generate(reader_compressor)
  let assert Ok(expected_revision) =
    fluid_ids.decompress(reader_compressor, expected_revision)
  runtime_core.tree_read(core, "A/_C", ["left", "1", "firstId"])
  |> expect.to_equal(
    Ok(Some(types.StringValue(fluid_ids.stable_id_to_string(first)))),
  )
  runtime_core.tree_read(core, "A/_C", ["left", "1", "secondId"])
  |> expect.to_equal(
    Ok(Some(types.StringValue(fluid_ids.stable_id_to_string(second)))),
  )
  runtime_core.tree_read(core, "A/_C", ["left", "0", "id"])
  |> expect.to_equal(
    Ok(Some(types.StringValue(fluid_ids.stable_id_to_string(third)))),
  )
  runtime_core.tree_read(core, "A/_C", ["child", "id"])
  |> expect.to_equal(
    Ok(Some(types.StringValue(fluid_ids.stable_id_to_string(fourth)))),
  )

  let assert Ok(#(edited, _, [_])) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      types.SetField(["child", "label"], types.StringValue("edited")),
    ])
  let assert Ok(channel.TreeState(tree)) = dict.get(edited.channels, "A/_C")
  let assert [commit] = tree_kernel.history_view(tree).pending
  commit.revision |> expect.to_equal(expected_revision)
}

fn blob(tree: fluid_summary.SummaryEntry, path: String) -> json.Json {
  let assert Ok(fluid_summary.SummaryBlob(bytes)) =
    fluid_summary.resolve(
      fluid_summary.SummaryHandle(path, fluid_summary.BlobHandle),
      Some(tree),
    )
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(value) = json.parse(text, wire.json_value_decoder())
  value
}

pub fn shared_tree_creation_round_trip_and_first_edit_test() {
  let created = initial()
  fluid_document.sequence_number(created) |> expect.to_equal(0)
  fluid_document.aliases(created) |> expect.to_equal([#("root", "A")])
  let assert Ok(encoded) = fluid_document.encode(created)
  let assert Ok(session) =
    fluid_ids.session_id("30000000-0000-4000-8000-000000000003")
  let assert Ok(view) =
    fluid_ids.stable_id("40000000-0000-4000-8000-000000000004")
  let assert Ok(loaded) = fluid_document.decode(encoded, None, session, view)
  let assert Ok(runtime_core.Complete(core)) =
    runtime_core.bootstrap_document(
      runtime_fixture.connected("reader", [], 0),
      loaded,
    )
  runtime_core.root_channel_address(core) |> expect.to_equal(Ok("A/root"))
  runtime_core.tree_read(core, "A/_C", [])
  |> expect.to_equal(
    Ok(
      Some(
        types.ObjectValue("creation.Root", [
          #("enabled", types.BooleanValue(True)),
          #("marker", types.NullValue),
          #(
            "point",
            types.ObjectValue("creation.Point", [
              #("x", types.NumberValue(42.0)),
            ]),
          ),
          #("title", types.StringValue("Native")),
        ]),
      ),
    ),
  )
  runtime_core.tree_read(core, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(types.StringValue("Native"))))
  runtime_core.tree_read(core, "A/_C", ["note"])
  |> expect.to_equal(Ok(None))
  runtime_core.tree_read(core, "A/_C", ["marker"])
  |> expect.to_equal(Ok(Some(types.NullValue)))
  runtime_core.has_pending_tree(core) |> expect.to_be_false()
  let assert Ok(#(edited, _, outbound)) =
    runtime_core.submit_tree_edits(core, "A/_C", [
      types.SetField(["title"], types.StringValue("First edit")),
    ])
  list.length(outbound) |> expect.to_equal(1)
  runtime_core.tree_read(edited, "A/_C", ["title"])
  |> expect.to_equal(Ok(Some(types.StringValue("First edit"))))
}

pub fn shared_tree_creation_preserves_routing_and_empty_history_test() {
  let assert Ok(tree) = fluid_document.encode(initial())
  blob(tree, "/.aliases")
  |> json.to_string
  |> expect.to_equal("[[\"root\",\"A\"]]")
  let header = blob(tree, "/.channels/A/.channels/root/header")
  json.parse(
    json.to_string(header),
    decode.at(["content", "tree", "value", "url"], decode.string),
  )
  |> expect.to_equal(Ok("/A/_C"))
  let detached =
    blob(
      tree,
      "/.channels/A/.channels/_C/indexes/DetachedFieldIndex/DetachedFieldIndexBlob",
    )
  json.parse(json.to_string(detached), decode.at(["maxId"], decode.int))
  |> expect.to_equal(Ok(0))
  let gc = blob(tree, "/gc/__gc_root")
  json.parse(
    json.to_string(gc),
    decode.at(
      ["gcNodes", "/A/root", "outboundRoutes"],
      decode.list(decode.string),
    ),
  )
  |> expect.to_equal(Ok(["/A", "/A/_C"]))
  blob(tree, "/.idCompressor")
  |> json.to_string
  |> expect.to_equal("\"AAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\"")
}

pub fn shared_tree_creation_request_contains_app_and_code_not_protocol_test() {
  let assert Ok(body) = fluid_document.encode_create_request(initial())
  let raw = json.to_string(body)
  json.parse(raw, decode.at(["sequenceNumber"], decode.int))
  |> expect.to_equal(Ok(0))
  let assert Ok(names) =
    json.parse(
      raw,
      decode.at(
        ["summary", "entries"],
        decode.list(decode.at(["path"], decode.string)),
      ),
    )
  list.contains(names, ".protocol") |> expect.to_be_false()
  list.contains(names, ".app") |> expect.to_be_false()
  list.contains(names, ".channels") |> expect.to_be_true()
  list.contains(names, ".idCompressor") |> expect.to_be_true()
  json.parse(raw, decode.at(["enableDiscovery"], decode.bool))
  |> expect.to_equal(Ok(False))
  json.parse(
    raw,
    decode.at(
      ["values"],
      decode.list({
        use key <- decode.field(0, decode.string)
        use package <- decode.field(
          1,
          decode.at(["value", "package"], decode.string),
        )
        decode.success(#(key, package))
      }),
    ),
  )
  |> expect.to_equal(Ok([#("code", "watershed-shared-tree")]))
}

pub fn shared_tree_creation_invalid_initial_values_test() {
  let #(session, view) = identity()
  let assert types.ObjectValue(kind, fields) = root()
  let wrong_nested =
    types.ObjectValue(
      kind,
      list.map(fields, fn(field) {
        case field.0 {
          "point" -> #(
            "point",
            types.ObjectValue("creation.Point", [
              #("x", types.StringValue("not a number")),
            ]),
          )
          _ -> field
        }
      }),
    )
  list.each(
    [
      None,
      Some(types.NullValue),
      Some(types.ObjectValue("creation.Root", [])),
      Some(types.StringValue("wrong root")),
      Some(wrong_nested),
      Some(types.ObjectValue(kind, [#("unknown", types.NullValue), ..fields])),
      Some(
        types.ObjectValue(kind, [
          #("title", types.StringValue("duplicate")),
          ..fields
        ]),
      ),
      Some(types.ObjectValue(kind, [#("note", types.NullValue), ..fields])),
    ],
    fn(value) {
      fluid_document.initial_tree(stored(), value, session, view)
      |> result.is_error
      |> expect.to_be_true()
    },
  )
}

@target(javascript)
pub fn shared_tree_creation_rejects_nonfinite_initial_numbers_test() -> Nil {
  let #(session, view) = identity()
  let infinity = 1.7976931348623157e308 *. 2.0
  let assert types.ObjectValue(kind, fields) = root()
  list.each([infinity, 0.0 -. infinity, infinity -. infinity], fn(number) {
    let root =
      types.ObjectValue(
        kind,
        list.map(fields, fn(field) {
          case field.0 {
            "point" -> #(
              "point",
              types.ObjectValue("creation.Point", [
                #("x", types.NumberValue(number)),
              ]),
            )
            _ -> field
          }
        }),
      )
    fluid_document.initial_tree(stored(), Some(root), session, view)
    |> result.is_error
    |> expect.to_be_true()
  })
}

pub fn shared_tree_creation_optional_root_and_other_schema_test() {
  let assert Ok(stored) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{
        \"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}
      },\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}",
    )
  let #(session, view) = identity()
  let assert Ok(summary) =
    fluid_document.initial_tree(stored, None, session, view)
  let assert Ok(encoded) = fluid_document.encode(summary)
  let assert Ok(_) = fluid_document.decode(encoded, None, session, view)
  Nil
}

pub fn shared_tree_creation_refuses_existing_checkpoint_test() {
  let assert Ok(summary) =
    fluid_document.native(5, 0, [], [
      #("watershed/root", channel.MapSnapshot([])),
    ])
  fluid_document.encode_create_request(summary)
  |> result.is_error
  |> expect.to_be_true()
}
