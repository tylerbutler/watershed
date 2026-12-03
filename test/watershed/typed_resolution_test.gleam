import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import test_support/expect
@target(javascript)
import watershed as facade
import watershed/schema
@target(javascript)
import watershed/sluice_js as driver
@target(javascript)
import watershed/transport_js
import watershed/tree as tree_api
import watershed/tree/error as tree_error
import watershed/tree/live_fixture
import watershed/tree/schema_builder as builder

@target(erlang)
import watershed/sluice as driver
@target(erlang)
import watershed_beam as facade

type Fields

pub fn typed_resolvers_reject_existing_channels_of_the_wrong_kind_test() {
  let hub = start("typed-kind")
  let document = connect(hub, "author")
  driver.settle(hub)
  let root = facade.root(document)
  let assert Ok(counter) = facade.create_counter(document)
  facade.resolve(document, facade.counter_handle_of(counter))
  |> expect.to_be_error()
  facade.resolve_counter(document, facade.handle_of(root))
  |> expect.to_be_error()
  facade.resolve_sequence_crdt(document, facade.handle_of(root))
  |> expect.to_be_error()
  facade.resolve_text_crdt(document, facade.handle_of(root))
  |> expect.to_be_error()
  let marker = facade.handle_of(root)
  [
    facade.resolve_or_map(document, marker) |> result.replace(Nil),
    facade.resolve_or_set(document, marker) |> result.replace(Nil),
    facade.resolve_register_map(document, marker) |> result.replace(Nil),
    facade.resolve_claims(document, marker) |> result.replace(Nil),
    facade.resolve_task_manager(document, marker) |> result.replace(Nil),
    facade.resolve_pn_counter(document, marker) |> result.replace(Nil),
    facade.resolve_g_counter(document, marker) |> result.replace(Nil),
    facade.resolve_lww_register(document, marker) |> result.replace(Nil),
    facade.resolve_lww_map(document, marker) |> result.replace(Nil),
    facade.resolve_pact_map(document, marker) |> result.replace(Nil),
    facade.resolve_fifo_work_queue(document, marker) |> result.replace(Nil),
    facade.resolve_json_ot(document, marker) |> result.replace(Nil),
    facade.resolve_rich_text_ot(document, marker) |> result.replace(Nil),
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
  ensure_wrong_kind(hub, document, facade.typed(root), field)
  facade.close(document)
}

pub fn typed_mv_resolution_preserves_the_public_wrong_kind_error_test() {
  let hub = start("typed-mv-error")
  let document = connect(hub, "author")
  driver.settle(hub)
  facade.resolve_mv_register(document, facade.handle_of(facade.root(document)))
  |> expect.to_equal(Error("address does not name an MV-register channel"))
  let missing =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/watershed/in-flight")),
    ])
  let assert Error(reason) = facade.resolve_mv_register(document, missing)
  string.contains(reason, "UnknownChannel") |> expect.to_be_true()
  facade.close(document)
}

pub fn typed_fields_and_children_bind_relative_markers_to_the_parent_test() {
  let compiled =
    builder.root(builder.string()) |> builder.compile |> expect.to_be_ok()
  let #(document, _) = live_fixture.tree(compiled, "seed")
  let store = facade.create_data_store(document) |> expect.to_be_ok()
  let parent = facade.data_store_root(store) |> expect.to_be_ok()
  let child = facade.create_map_in(document, store) |> expect.to_be_ok()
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

pub fn typed_setters_reject_foreign_roots_and_channels_without_mutation_test() {
  let hub = start("typed-owner")
  let document = connect(hub, "author")
  let foreign_hub = start("typed-owner-foreign")
  let foreign = connect(foreign_hub, "peer")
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
  ensure_foreign_parent(document, peer, counter_field)
  facade.set_child(root, child, root) |> expect.to_equal(Ok(Nil))
  let assert [#("child", Error(_))] = facade.typed_children(foreign, root)
  facade.set_map_field(root, channel, facade.untyped(root))
  |> expect.to_equal(Ok(Nil))
  let raw =
    facade.resolve(document, facade.handle_of(facade.untyped(peer)))
    |> expect.to_be_ok()
  facade.set(raw, "path-only", json.int(1))
  facade.get(facade.untyped(root), "path-only")
  |> expect.to_equal(Ok(json.int(1)))
  facade.has(facade.untyped(peer), "path-only") |> expect.to_be_false()
  facade.close(document)
  facade.close(foreign)
}

pub fn typed_resolution_keeps_alias_detached_and_pending_handle_behavior_test() {
  let hub = start("typed-handle-boundaries")
  let document = connect(hub, "author")
  driver.settle(hub)
  let counter = facade.create_counter(document) |> expect.to_be_ok()
  let detached =
    facade.resolve_counter(document, facade.counter_handle_of(counter))
    |> expect.to_be_ok()
  facade.increment(detached, 4)
  facade.counter_value(counter) |> expect.to_equal(Ok(4))
  let alias =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/root/root")),
    ])
  let map = facade.resolve(document, alias) |> expect.to_be_ok()
  facade.handle_of(map)
  |> expect.to_equal(facade.handle_of(facade.root(document)))
  let pending =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/watershed/root")),
      #("payloadPending", json.bool(True)),
    ])
  let assert Error(reason) = facade.resolve(document, pending)
  string.contains(reason, "UnsupportedHandle") |> expect.to_be_true()
  let absent =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/watershed/in-flight")),
    ])
  let assert Error(reason) = facade.resolve_counter(document, absent)
  string.contains(reason, "UnknownChannel") |> expect.to_be_true()
  facade.close(document)
}

pub fn typed_tree_fields_bind_relative_markers_and_preserve_tree_errors_test() {
  let declaration = builder.root(builder.string())
  let compiled = builder.compile(declaration) |> expect.to_be_ok()
  let #(document, original) = live_fixture.tree(compiled, "seed")
  let root = facade.resolve_root(document) |> expect.to_be_ok()
  let field = schema.channel_field("relative")
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("_C")),
    ])
  facade.set(root, "relative", marker)
  let assert Ok(Some(opened)) =
    facade.resolve_tree_field(document, facade.typed(root), field, declaration)
  tree_api.handle_of(opened) |> expect.to_equal(tree_api.handle_of(original))
  let pending =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/_C")),
      #("payloadPending", json.bool(True)),
    ])
  let assert Error(tree_error.InvalidHandle(_)) =
    facade.resolve_tree(document, pending, declaration)
  facade.set(
    root,
    "relative",
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("root")),
    ]),
  )
  let assert Error(tree_error.WrongChannel(_, _)) =
    facade.resolve_tree_field(document, facade.typed(root), field, declaration)
  facade.close(document)
}

pub fn typed_tree_setters_validate_the_runtime_owner_test() {
  let declaration = builder.root(builder.string())
  let compiled = builder.compile(declaration) |> expect.to_be_ok()
  let #(document, owned) = live_fixture.tree(compiled, "owned")
  let #(foreign, tree) = live_fixture.tree(compiled, "peer")
  let root = facade.resolve_root(document) |> expect.to_be_ok() |> facade.typed
  let field: schema.ChannelField(Fields, schema.TreeChannel) =
    schema.channel_field("other-tree")
  facade.set_tree_field(root, field, tree) |> expect.to_be_error()
  facade.has(facade.untyped(root), "other-tree") |> expect.to_be_false()
  facade.set_tree_field(root, field, owned) |> expect.to_equal(Ok(Nil))
  let peer_root =
    facade.resolve_root(foreign) |> expect.to_be_ok() |> facade.typed
  facade.resolve_tree_field(document, peer_root, field, declaration)
  |> expect.to_be_error()
  facade.close(document)
  facade.close(foreign)
}

@target(javascript)
fn start(name: String) -> driver.Sluice {
  driver.start(tenant: "default", document: name)
}

@target(erlang)
fn start(name: String) -> driver.Sluice {
  driver.start(tenant: "default", document: name) |> expect.to_be_ok()
}

@target(javascript)
fn connect(hub: driver.Sluice, user: String) -> facade.Document(root) {
  driver.connect(hub, user)
}

@target(erlang)
fn connect(hub: driver.Sluice, user: String) -> facade.Document(root) {
  driver.connect(hub, user) |> expect.to_be_ok()
}

@target(javascript)
fn ensure_wrong_kind(
  hub: driver.Sluice,
  document: facade.Document(root),
  root: facade.TypedMap(Fields),
  field: schema.ChannelField(Fields, schema.CounterChannel),
) -> Nil {
  let outcome = transport_js.new_cell([])
  facade.ensure_counter(document, root, field, fn(result) {
    transport_js.set_cell(outcome, [result])
  })
  driver.settle(hub)
  list.repeat(Nil, 30)
  |> list.each(fn(_) { driver.advance(hub, 200) })
  let assert [Error(reason)] = transport_js.get_cell(outcome)
  string.contains(reason, "WrongChannelType") |> expect.to_be_true()
}

@target(javascript)
fn ensure_foreign_parent(
  document: facade.Document(root),
  parent: facade.TypedMap(Fields),
  field: schema.ChannelField(Fields, schema.CounterChannel),
) -> Nil {
  let outcomes = transport_js.new_cell([])
  facade.ensure_counter(document, parent, field, fn(outcome) {
    transport_js.set_cell(outcomes, [outcome])
  })
  let assert [Error(_)] = transport_js.get_cell(outcomes)
  Nil
}

@target(erlang)
fn ensure_foreign_parent(
  document: facade.Document(root),
  parent: facade.TypedMap(Fields),
  field: schema.ChannelField(Fields, schema.CounterChannel),
) -> Nil {
  facade.ensure_counter(document, parent, field) |> expect.to_be_error()
  Nil
}

@target(erlang)
fn ensure_wrong_kind(
  hub: driver.Sluice,
  document: facade.Document(root),
  root: facade.TypedMap(Fields),
  field: schema.ChannelField(Fields, schema.CounterChannel),
) -> Nil {
  driver.settle(hub)
  let assert Error(reason) = facade.ensure_counter(document, root, field)
  string.contains(reason, "WrongChannelType") |> expect.to_be_true()
}
