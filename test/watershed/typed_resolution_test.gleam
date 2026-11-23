import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import startest/expect
@target(javascript)
import watershed as facade
@target(javascript)
import watershed/runtime_core
import watershed/schema
@target(javascript)
import watershed/sluice_js as driver
@target(javascript)
import watershed/transport_js
@target(javascript)
import watershed/tree/runtime_fixture
@target(javascript)
import watershed/tree/schema_builder as builder
@target(javascript)
import watershed/tree/types

type Fields

@target(javascript)
pub fn typed_resolvers_reject_existing_channels_of_the_wrong_kind_test() {
  let hub = driver.start(tenant: "default", document: "typed-kind")
  let document = driver.connect(hub, "author")
  driver.settle(hub)
  let root = facade.root(document)
  let assert Ok(counter) = facade.create_counter(document)
  facade.resolve(document, facade.counter_handle_of(counter))
  |> expect.to_be_error()
  facade.resolve_counter(document, facade.handle_of(root))
  |> expect.to_be_error()
  facade.resolve_sequence(document, facade.handle_of(root))
  |> expect.to_be_error()
  facade.resolve_text(document, facade.handle_of(root))
  |> expect.to_be_error()
  let marker = facade.handle_of(root)
  [
    facade.resolve_or_map(document, marker) |> result.replace(Nil),
    facade.resolve_or_set(document, marker) |> result.replace(Nil),
    facade.resolve_register_collection(document, marker) |> result.replace(Nil),
    facade.resolve_claims(document, marker) |> result.replace(Nil),
    facade.resolve_task_manager(document, marker) |> result.replace(Nil),
    facade.resolve_pn_counter(document, marker) |> result.replace(Nil),
    facade.resolve_g_counter(document, marker) |> result.replace(Nil),
    facade.resolve_lww_register(document, marker) |> result.replace(Nil),
    facade.resolve_lww_map(document, marker) |> result.replace(Nil),
    facade.resolve_mv_register(document, marker) |> result.replace(Nil),
    facade.resolve_pact_map(document, marker) |> result.replace(Nil),
    facade.resolve_ordered_collection(document, marker) |> result.replace(Nil),
    facade.resolve_json_ot(document, marker) |> result.replace(Nil),
    facade.resolve_rich_text(document, marker) |> result.replace(Nil),
    facade.resolve_g_set(document, marker) |> result.replace(Nil),
    facade.resolve_two_p_set(document, marker) |> result.replace(Nil),
    facade.resolve_directory(document, marker) |> result.replace(Nil),
  ]
  |> list.each(fn(outcome) {
    let assert Error(reason) = outcome
    string.contains(reason, "WrongChannelType") |> expect.to_be_true()
  })
  let field: schema.ChannelField(Fields, schema.CounterChannel) =
    schema.channel_field("wrong")
  facade.set(root, "wrong", facade.handle_of(root))
  let outcome = transport_js.new_cell([])
  facade.ensure_counter(document, facade.typed(root), field, fn(result) {
    transport_js.set_cell(outcome, [result])
  })
  driver.settle(hub)
  list.repeat(Nil, 30)
  |> list.each(fn(_) { driver.advance(hub, 200) })
  let assert [Error(reason)] = transport_js.get_cell(outcome)
  string.contains(reason, "WrongChannelType") |> expect.to_be_true()
  facade.close(document)
}

@target(javascript)
pub fn typed_fields_and_children_bind_relative_markers_to_the_parent_test() {
  let hub = driver.start(tenant: "default", document: "typed-relative")
  let document = driver.connect(hub, "author")
  driver.settle(hub)
  let parent = facade.root(document)
  let child = facade.create_map(document) |> expect.to_be_ok()
  let assert [_, _, child_id] =
    facade.handle_of(child)
    |> json.to_string
    |> relative_parts
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string(child_id)),
    ])
  facade.set(parent, "child", marker)
  let field: schema.ChildField(Fields, Fields) = schema.child_field("child")
  let assert Some(resolved) =
    facade.resolve_child(document, facade.typed(parent), field)
    |> expect.to_be_ok()
  facade.set(facade.untyped(resolved), "value", json.int(7))
  facade.get(child, "value") |> expect.to_equal(Ok(json.int(7)))
  let assert [#("child", Ok(enumerated))] =
    facade.typed_children(document, facade.typed(parent))
  facade.get(facade.untyped(enumerated), "value")
  |> expect.to_equal(Ok(json.int(7)))
  let channel: schema.ChannelField(Fields, schema.MapChannel) =
    schema.channel_field("child")
  let assert Some(resolved_map) =
    facade.resolve_map_field(document, facade.typed(parent), channel)
    |> expect.to_be_ok()
  facade.get(resolved_map, "value") |> expect.to_equal(Ok(json.int(7)))
  facade.close(document)
}

fn relative_parts(encoded: String) -> List(String) {
  let assert Ok(url) =
    json.parse(encoded, {
      use url <- decode.field("url", decode.string)
      decode.success(url)
    })
  string.split(url, "/")
}

@target(javascript)
pub fn typed_setters_reject_foreign_roots_and_channels_without_mutation_test() {
  let hub = driver.start(tenant: "default", document: "typed-owner")
  let document = driver.connect(hub, "author")
  let foreign_hub =
    driver.start(tenant: "default", document: "typed-owner-foreign")
  let foreign = driver.connect(foreign_hub, "peer")
  driver.settle(hub)
  driver.settle(foreign_hub)
  let root = facade.root_typed(document)
  let peer = facade.root_typed(foreign)
  let child: schema.ChildField(Fields, Fields) = schema.child_field("child")
  let channel: schema.ChannelField(Fields, schema.MapChannel) =
    schema.channel_field("map")
  let counter_field: schema.ChannelField(Fields, schema.CounterChannel) =
    schema.channel_field("counter")
  let assert Ok(counter) = facade.create_counter(foreign)
  facade.set_child(root, child, peer) |> expect.to_be_error()
  facade.set_map_field(root, channel, facade.untyped(peer))
  |> expect.to_be_error()
  facade.set_counter_field(root, counter_field, counter)
  |> expect.to_be_error()
  facade.entries(facade.untyped(root)) |> expect.to_equal([])
  facade.resolve_child(document, peer, child) |> expect.to_be_error()
  facade.resolve_counter_field(document, peer, counter_field)
  |> expect.to_be_error()
  facade.set_child(root, child, root) |> expect.to_equal(Ok(Nil))
  let assert [#("child", Error(_))] = facade.typed_children(foreign, root)
  facade.set_map_field(root, channel, facade.untyped(root))
  |> expect.to_equal(Ok(Nil))
  facade.close(document)
  facade.close(foreign)
}

@target(javascript)
pub fn typed_tree_setters_validate_the_runtime_owner_test() {
  let input =
    runtime_fixture.routed_array_seed_input(
      "rootArray",
      types.ArrayValue("org.watershed.shared-tree.m3.Items", []),
    )
    |> expect.to_be_ok()
  let seed = runtime_core.bootstrap_seed(input) |> expect.to_be_ok()
  let hub = driver.start(tenant: "default", document: "typed-tree-owner")
  let document = driver.connect_seeded(hub, "author", seed)
  let foreign = driver.connect_seeded(hub, "peer", seed)
  driver.settle(hub)
  let declaration = builder.root(builder.string())
  let tree =
    facade.create_tree(foreign, declaration, "peer") |> expect.to_be_ok()
  let root = facade.resolve_root(document) |> expect.to_be_ok() |> facade.typed
  let field: schema.ChannelField(Fields, schema.TreeChannel) =
    schema.channel_field("other-tree")
  facade.set_tree_field(root, field, tree) |> expect.to_be_error()
  facade.has(facade.untyped(root), "other-tree") |> expect.to_be_false()
  let owned =
    facade.create_tree(document, declaration, "owned") |> expect.to_be_ok()
  facade.set_tree_field(root, field, owned) |> expect.to_equal(Ok(Nil))
  let peer_root =
    facade.resolve_root(foreign) |> expect.to_be_ok() |> facade.typed
  facade.resolve_tree_field(document, peer_root, field, declaration)
  |> expect.to_be_error()
  facade.close(document)
  facade.close(foreign)
}
