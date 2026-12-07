@target(erlang)
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import test_support/expect
@target(javascript)
import watershed as facade
import watershed/tree as live
import watershed/tree/branch
import watershed/tree/compile_work
import watershed/tree/error as tree_error
import watershed/tree/live_fixture as fixture
import watershed/tree/live_types as protocol
import watershed/tree/schema
import watershed/tree/schema_builder as builder
import watershed/tree/types
@target(erlang)
import watershed_beam as facade

type Parent {
  Parent(first: Nil, optional: Option(Nil))
}

fn token() -> protocol.ViewToken {
  protocol.view_token(
    branch.origin("context", "document", "tree"),
    types.DocumentCheckout,
    0,
  )
}

fn backend() -> live.Backend {
  backend_for(
    types.ObjectValue("context.Parent", [
      #("first", types.ObjectValue("context.Node", [])),
    ]),
  )
}

fn backend_for(snapshot: types.TreeValue) -> live.Backend {
  live.Backend(
    address: "tree",
    request: fn(request) {
      case request {
        protocol.Bind(_) -> Ok(protocol.Bound(token()))
        protocol.RootAcquire(_, _) ->
          Ok(
            protocol.Acquired(
              Some(protocol.NodeEvidence(
                protocol.anchor_token(token(), 0),
                schema.value_identifier(snapshot),
                snapshot,
              )),
            ),
          )
        protocol.PropertyRead(_, _) -> Ok(protocol.Snapshot(None))
        protocol.ChildAcquire(_, _) | protocol.Narrow(_, _) ->
          Ok(protocol.Acquired(None))
        protocol.PropertySet(_, _, _) -> Ok(protocol.Done)
        _ -> Error(tree_error.RuntimeFailure("Unexpected context test request"))
      }
    },
    subscribe: fn(_) { Error(tree_error.ClosedTree) },
    changes: fn(_) { Error(tree_error.ClosedTree) },
    rebind: fn(_) { backend_for(snapshot) },
  )
}

pub fn typed_context_reuses_validated_recursive_declarations_test() {
  let counter = compile_work.new()
  let f = builder.factory("context")
  let node =
    builder.recursive(f, "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(builder.object0(f, "Node"))
    })
  compile_work.value(counter) |> expect.to_equal(1)
  let first = builder.required("first", node, fn(v: Parent) { v.first })
  let optional =
    builder.optional("optional", node, fn(v: Parent) { v.optional })
  let parent = builder.object2(f, "Parent", Parent, first, optional)
  let assert Ok(compiled) = parent |> builder.root |> builder.compile
  let assert Ok(tree) = live.bind(compiled, backend())
  let assert Ok(reference) = live.required_root(tree)
  compile_work.value(counter) |> expect.to_equal(1)
  list.repeat(Nil, 5)
  |> list.each(fn(_) {
    live.get(reference, first) |> expect.to_be_error
    live.get(reference, optional) |> expect.to_equal(Ok(None))
    live.child(reference, first) |> expect.to_be_error
    live.optional_child(reference, optional) |> expect.to_equal(Ok(None))
    live.narrow(reference, node) |> expect.to_equal(Ok(None))
    live.set(reference, optional, None) |> expect.to_equal(Ok(Nil))
    live.set_new(reference, optional, None) |> expect.to_equal(Ok(Nil))
  })
  compile_work.value(counter) |> expect.to_equal(1)
  live.set(reference, first, Nil) |> expect.to_equal(Ok(Nil))
  live.set_new(reference, first, Nil) |> expect.to_equal(Ok(Nil))
  compile_work.value(counter) |> expect.to_equal(1)
}

pub fn typed_context_checks_unrecognized_and_malformed_descriptors_test() {
  let counter = compile_work.new()
  let f = builder.factory("context")
  let first =
    builder.required("first", builder.object0(f, "Node"), fn(v: Parent) {
      v.first
    })
  let optional =
    builder.optional("optional", builder.object0(f, "Node"), fn(v: Parent) {
      v.optional
    })
  let parent = builder.object2(f, "Parent", Parent, first, optional)
  let assert Ok(compiled) = parent |> builder.root |> builder.compile
  let assert Ok(tree) = live.bind(compiled, backend())
  let assert Ok(reference) = live.required_root(tree)
  let malformed =
    builder.recursive(f, "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(builder.object0(f, "Wrong"))
    })
  let property = builder.required("first", malformed, fn(v: Parent) { v.first })
  let assert Error(tree_error.InvalidSchema(_)) = live.get(reference, property)
  let assert Error(tree_error.InvalidSchema(_)) =
    live.narrow(reference, malformed)
  compile_work.value(counter) |> expect.to_equal(1)
  let foreign =
    builder.recursive(builder.factory("foreign"), "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(builder.object0(builder.factory("foreign"), "Node"))
    })
  live.narrow(reference, foreign) |> expect.to_equal(Ok(None))
  compile_work.value(counter) |> expect.to_equal(2)
  let invalid = builder.object0(builder.factory(""), "Node")
  let assert Error(tree_error.InvalidSchema(_)) =
    live.narrow(reference, invalid)
  let target = builder.object0(f, "Target")
  let conflicting =
    builder.object1(
      f,
      "Target",
      fn(_) { Nil },
      builder.required("label", builder.string(), fn(_) { "" }),
    )
  let wrapper =
    builder.object2(
      f,
      "Node",
      fn(_, _) { Nil },
      builder.required("left", target, fn(_) { Nil }),
      builder.required("right", conflicting, fn(_) { Nil }),
    )
  let assert Error(tree_error.InvalidSchema(_)) =
    live.narrow(reference, wrapper)
  Nil
}

type Unit {
  Unit
}

pub fn typed_context_keeps_each_descriptors_typed_codec_test() {
  let f = builder.factory("context")
  let assert Ok(compiled) =
    builder.object0(f, "Node") |> builder.root |> builder.compile
  let other = builder.object(f, "Node", [], fn(_) { Ok(Unit) })
  let assert Ok(codec) =
    builder.compile_field(builder.context(compiled), builder.root(other))
  let encoded = Some(types.ObjectValue("context.Node", []))
  builder.encode_field(codec, Unit) |> expect.to_equal(Ok(encoded))
  builder.decode_field(codec, encoded) |> expect.to_equal(Ok(Unit))
  let named =
    builder.object1(
      f,
      "Node",
      fn(label) { label },
      builder.required("label", builder.string(), fn(label) { label }),
    )
  let assert Ok(codec) =
    builder.compile_field(builder.context(compiled), builder.root(named))
  let encoded =
    Some(
      types.ObjectValue("context.Node", [
        #("label", types.StringValue("independent")),
      ]),
    )
  builder.decode_field(codec, encoded) |> expect.to_equal(Ok("independent"))
}

type Chain {
  Chain(next: Option(Chain))
}

type OtherChain {
  OtherChain(next: Option(OtherChain))
}

fn chain(counter: compile_work.Counter) -> builder.Node(Chain) {
  let f = builder.factory("context")
  builder.recursive(f, "Chain", fn(self) {
    compile_work.increment(counter)
    builder.template_object1(
      f,
      "Chain",
      Chain,
      builder.template_optional("next", self, fn(v: Chain) { v.next }),
    )
  })
}

pub fn typed_context_retains_standalone_recursive_validation_test() {
  let counter = compile_work.new()
  let node = chain(counter)
  let assert Ok(compiled) = node |> builder.root |> builder.compile
  compile_work.value(counter) |> expect.to_equal(1)
  let assert Ok(_) =
    builder.compile_field(builder.context(compiled), builder.root(node))
  compile_work.value(counter) |> expect.to_equal(1)
  let other_counter = compile_work.new()
  let other =
    builder.recursive(builder.factory("context"), "Chain", fn(self) {
      compile_work.increment(other_counter)
      builder.template_object1(
        builder.factory("context"),
        "Chain",
        OtherChain,
        builder.template_optional("next", self, fn(v: OtherChain) { v.next }),
      )
    })
  let assert Ok(codec) =
    builder.compile_field(builder.context(compiled), builder.root(other))
  let value = OtherChain(Some(OtherChain(None)))
  list.repeat(Nil, 8)
  |> list.each(fn(_) {
    let assert Ok(encoded) = builder.encode_field(codec, value)
    builder.decode_field(codec, encoded) |> expect.to_equal(Ok(value))
  })
  compile_work.value(counter) |> expect.to_equal(1)
  compile_work.value(other_counter) |> expect.to_equal(1)
}

type RecursiveParent {
  RecursiveParent(first: Chain, optional: Option(Chain))
}

@target(javascript)
fn close(document) {
  facade.close(document)
}

@target(erlang)
fn close(document) {
  let runtime = facade.runtime_subject(document)
  let assert Ok(owner) = process.subject_owner(runtime)
  let monitor = process.monitor(owner)
  facade.close(document)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> expect.to_equal(Ok(Nil))
  process.demonitor_process(monitor)
}

pub opaque type RecursiveWork {
  RecursiveWork(run: fn() -> Nil, count: fn() -> Int, close: fn() -> Nil)
}

pub fn recursive_hot_path_fixture() -> RecursiveWork {
  let counter = compile_work.new()
  let node = chain(counter)
  let f = builder.factory("context")
  let first =
    builder.required("first", node, fn(v: RecursiveParent) { v.first })
  let optional =
    builder.optional("optional", node, fn(v: RecursiveParent) { v.optional })
  let next = builder.optional("next", node, fn(v: Chain) { v.next })
  let assert Ok(compiled) =
    builder.object2(f, "RecursiveParent", RecursiveParent, first, optional)
    |> builder.root
    |> builder.compile
  let value =
    list.fold(list.repeat(Nil, 12), Chain(None), fn(value, _) {
      Chain(Some(value))
    })
  let #(document, tree) =
    fixture.tree(compiled, RecursiveParent(value, Some(value)))
  let assert Ok(reference) = live.required_root(tree)
  RecursiveWork(
    fn() {
      live.get(reference, first) |> expect.to_equal(Ok(value))
      live.get(reference, optional) |> expect.to_equal(Ok(Some(value)))
      let assert Ok(child) = live.child(reference, first)
      live.read(child) |> expect.to_equal(Ok(value))
      let assert Ok(Some(child)) = live.optional_child(reference, optional)
      live.get(child, next) |> expect.to_equal(Ok(value.next))
      let assert Ok(Some(narrowed)) = live.narrow(child, node)
      live.read(narrowed) |> expect.to_equal(Ok(value))
      live.transaction(tree, [], fn(_) {
        live.set(reference, first, value) |> expect.to_equal(Ok(Nil))
        live.set(reference, optional, Some(value)) |> expect.to_equal(Ok(Nil))
        live.set_new(reference, optional, Some(value))
        |> expect.to_equal(Ok(Nil))
        Error(Nil)
      })
      |> expect.to_equal(Error(live.Aborted(Nil)))
    },
    fn() { compile_work.value(counter) },
    fn() { close(document) },
  )
}

pub fn recursive_hot_path_access(work: RecursiveWork) -> Nil {
  work.run()
}

pub fn recursive_hot_path_declarations(work: RecursiveWork) -> Int {
  work.count()
}

pub fn recursive_hot_path_close(work: RecursiveWork) -> Nil {
  work.close()
}

pub fn typed_context_recursive_values_do_not_rebuild_declarations_test() {
  let work = recursive_hot_path_fixture()
  list.repeat(Nil, 8)
  |> list.each(fn(_) { recursive_hot_path_access(work) })
  recursive_hot_path_declarations(work) |> expect.to_equal(1)
  recursive_hot_path_close(work)
}

type Identified {
  Identified(id: builder.Identifier)
}

pub fn typed_context_preserves_identifier_validation_modes_and_paths_test() {
  let node =
    builder.object1(
      builder.factory("context"),
      "Identified",
      Identified,
      builder.identifier("id", fn(v: Identified) { v.id }),
    )
  let assert Ok(compiled) = node |> builder.root |> builder.compile
  let assert Ok(codec) =
    builder.compile_field(builder.context(compiled), builder.root(node))
  let generated = Identified(builder.Generate)
  builder.encode_field(codec, generated)
  |> expect.to_equal(builder.encode(compiled, generated))
  builder.encode_field_new(codec, generated)
  |> expect.to_equal(builder.encode_new(compiled, generated))
  let missing = Some(types.ObjectValue("context.Identified", []))
  builder.decode_field(codec, missing)
  |> expect.to_equal(builder.decode(compiled, missing))
}

pub fn typed_context_validates_same_named_recursive_replacements_before_access_test() {
  let counter = compile_work.new()
  let f = builder.factory("context")
  let original =
    builder.recursive(f, "Node", fn(_) {
      builder.template(builder.object0(f, "Node"))
    })
  let first = builder.required("first", original, fn(v: Parent) { v.first })
  let optional =
    builder.optional("optional", original, fn(v: Parent) { v.optional })
  let assert Ok(compiled) =
    builder.object2(f, "Parent", Parent, first, optional)
    |> builder.root
    |> builder.compile
  let assert Ok(tree) = live.bind(compiled, backend())
  let assert Ok(reference) = live.required_root(tree)
  let empty = builder.object0(f, "Target")
  let nonempty =
    builder.object1(
      f,
      "Target",
      fn(_) { Nil },
      builder.required("label", builder.string(), fn(_) { "" }),
    )
  let conflicting =
    builder.object2(
      f,
      "Node",
      fn(_, _) { Nil },
      builder.required("left", empty, fn(_) { Nil }),
      builder.required("right", nonempty, fn(_) { Nil }),
    )
  let duplicate =
    builder.object2(
      f,
      "Node",
      fn(_, _) { Nil },
      builder.required("label", builder.string(), fn(_) { "" }),
      builder.required("label", builder.string(), fn(_) { "" }),
    )
  let replacements = [
    builder.recursive(f, "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(builder.object0(f, "Wrong"))
    }),
    builder.recursive(f, "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(conflicting)
    }),
    builder.recursive(f, "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(duplicate)
    }),
  ]
  list.each(replacements, fn(node) {
    let assert Error(reason) = node |> builder.root |> builder.compile
    let initial = compile_work.value(counter)
    let required = builder.required("first", node, fn(v: Parent) { v.first })
    let optional =
      builder.optional("optional", node, fn(v: Parent) { v.optional })
    live.get(reference, required)
    |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
    live.set(reference, required, Nil)
    |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
    live.set_new(reference, required, Nil)
    |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
    live.child(reference, required)
    |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
    live.optional_child(reference, optional)
    |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
    live.narrow(reference, node)
    |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
    compile_work.value(counter) |> expect.to_equal(initial)
  })
}

pub fn typed_context_does_not_reuse_same_named_recursive_constructor_test() {
  let counter = compile_work.new()
  let f = builder.factory("context")
  let original =
    builder.recursive(f, "Node", fn(_) {
      builder.template(builder.object0(f, "Node"))
    })
  let assert Ok(compiled) = original |> builder.root |> builder.compile
  let replacement =
    builder.recursive(f, "Node", fn(_) {
      compile_work.increment(counter)
      builder.template(builder.object(f, "Node", [], fn(_) { Ok(Unit) }))
    })
  let assert Ok(codec) =
    builder.compile_field(builder.context(compiled), builder.root(replacement))
  compile_work.value(counter) |> expect.to_equal(1)
  let encoded = Some(types.ObjectValue("context.Node", []))
  builder.encode_field(codec, Unit) |> expect.to_equal(Ok(encoded))
  builder.decode_field(codec, encoded) |> expect.to_equal(Ok(Unit))
  compile_work.value(counter) |> expect.to_equal(1)
}

pub fn typed_context_validates_fresh_recursive_descriptors_with_the_same_definition_test() {
  let state = compile_work.new()
  let f = builder.factory("context")
  let define = fn(_) {
    builder.template(case compile_work.value(state) {
      0 -> builder.object0(f, "Node")
      _ -> builder.object0(f, "Wrong")
    })
  }
  let original = builder.recursive(f, "Node", define)
  let first = builder.required("first", original, fn(v: Parent) { v.first })
  let optional =
    builder.optional("optional", original, fn(v: Parent) { v.optional })
  let assert Ok(compiled) =
    builder.object2(f, "Parent", Parent, first, optional)
    |> builder.root
    |> builder.compile
  let assert Ok(tree) = live.bind(compiled, backend())
  let assert Ok(reference) = live.required_root(tree)
  compile_work.increment(state)
  let replacement = builder.recursive(f, "Node", define)
  let assert Error(reason) = replacement |> builder.root |> builder.compile
  let property =
    builder.required("first", replacement, fn(v: Parent) { v.first })
  live.get(reference, property)
  |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
  live.narrow(reference, replacement)
  |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
}

pub fn typed_context_rejects_invalid_finite_nested_declarations_test() {
  let f = builder.factory("context")
  let bad_b =
    builder.recursive(f, "B", fn(_) {
      builder.template(builder.object0(f, "WrongB"))
    })
  let nested_a =
    builder.recursive(f, "A", fn(_) {
      builder.template(builder.object1(
        f,
        "A",
        fn(_) { Nil },
        builder.optional("child", bad_b, fn(_) { None }),
      ))
    })
  let outer_a =
    builder.recursive(f, "A", fn(self) {
      let inner_b =
        builder.template_object1(
          f,
          "B",
          fn(_) { Nil },
          builder.template_optional("next", self, fn(_) { None }),
        )
      builder.template_object1(
        f,
        "A",
        fn(_) { Nil },
        builder.template_optional("child", inner_b, fn(_) { None }),
      )
    })
  let assert Ok(compiled) = outer_a |> builder.root |> builder.compile
  let assert Ok(tree) =
    live.bind(compiled, backend_for(types.ObjectValue("context.A", [])))
  let assert Ok(reference) = live.required_root(tree)
  let assert Error(reason) = nested_a |> builder.root |> builder.compile
  let property = builder.optional("child", nested_a, fn(_: Nil) { None })
  live.get(reference, property)
  |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
  live.optional_child(reference, property)
  |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
  live.narrow(reference, nested_a)
  |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
  live.narrow(reference, bad_b)
  |> expect.to_equal(Error(tree_error.InvalidSchema(reason)))
}
