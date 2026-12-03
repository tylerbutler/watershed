import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect
import watershed/fluid_ids
import watershed/tree/change
import watershed/tree/forest
import watershed/tree/optional_field
import watershed/tree/schema
import watershed/tree/sequence_field
import watershed/tree/shared_change
import watershed/tree/types.{
  type AtomId, type Edit, type TreeError, type TreeValue, AtomId, ClearField,
  CorruptData, InvalidEdit, InvalidHistory, NullValue, NumberValue, ObjectValue,
  SetField, StringValue,
}

const tree_schema =
  "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},\"Point\":{\"kind\":{\"object\":{\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]},\"y\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}},\"Root\":{\"kind\":{\"object\":{\"point\":{\"kind\":\"Value\",\"types\":[\"Point\"]},\"note\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"

fn revision(value: String) -> fluid_ids.StableId {
  let assert Ok(id) = fluid_ids.stable_id(value)
  id
}

fn revision_a() -> fluid_ids.StableId {
  revision("00000000-0000-4000-8000-0000000000a0")
}

fn revision_b() -> fluid_ids.StableId {
  revision("00000000-0000-4000-8000-0000000000b0")
}

fn revision_c() -> fluid_ids.StableId {
  revision("00000000-0000-4000-8000-0000000000c0")
}

fn nonlexical_a() -> fluid_ids.StableId {
  revision("a0000000-0000-4000-8000-000000000000")
}

fn nonlexical_b() -> fluid_ids.StableId {
  revision("b0000000-0000-4000-8000-000000000000")
}

fn test_identity_order() -> change.IdentityOrder {
  let assert Ok(identity_order) =
    change.identity_order([
      #(revision_a(), 4),
      #(revision_b(), 5),
      #(revision_c(), 6),
      #(revision("00000000-0000-4000-8000-0000000000d0"), 7),
    ])
  identity_order
}

fn checked(data: change.ChangeData) -> Result(change.Changeset, TreeError) {
  change.from_data(data, test_identity_order())
}

fn edit(
  schema: schema.StoredSchema,
  forest: forest.Forest,
  revision: fluid_ids.StableId,
  operation: Edit,
) -> Result(change.Changeset, TreeError) {
  change.edit(schema, forest, revision, operation, test_identity_order())
}

fn atom(local_id: Int) -> AtomId {
  AtomId(Some(revision_a()), local_id)
}

fn atom_b(local_id: Int) -> AtomId {
  AtomId(Some(revision_b()), local_id)
}

fn node_change(
  fields: List(#(String, change.FieldChange)),
) -> change.NodeChange {
  change.NodeChange(
    fields:,
    node_exists_constraint: None,
    node_exists_constraint_on_revert: None,
  )
}

fn empty_data() -> change.ChangeData {
  change.ChangeData(
    max_local_id: -1,
    revisions: [],
    fields: [],
    nodes: [],
    parents: [],
    aliases: [],
    builds: [],
    destroys: [],
    refreshers: [],
    cross_field_keys: [],
    constraint_violation_count: 0,
  )
}

fn synthetic_first_data() -> change.ChangeData {
  let root =
    change.OptionalField(optional_field.FieldChange(
      [],
      [#(optional_field.Active, atom_b(4))],
      Some(optional_field.Replacement(
        True,
        Some(optional_field.Detached(atom(30))),
        atom(31),
      )),
    ))
  let nested = change.ValueField(optional_field.set(False, atom(40), atom(41)))
  let pruned_optional =
    change.OptionalField(optional_field.FieldChange(
      [],
      [#(optional_field.Active, atom(5))],
      None,
    ))
  change.ChangeData(
    ..empty_data(),
    max_local_id: 41,
    revisions: [change.RevisionInfo(revision_a(), None)],
    fields: [#("root", root)],
    nodes: [
      #(
        atom(4),
        node_change([
          #("nested-required", nested),
          #("pruned-optional", pruned_optional),
        ]),
      ),
      #(atom(5), node_change([])),
    ],
    parents: [
      #(atom(4), change.ParentField(None, "root")),
      #(atom(5), change.ParentField(Some(atom(4)), "pruned-optional")),
    ],
    aliases: [#(atom_b(4), atom(4))],
    builds: [forest.Build(atom(20), [StringValue("built")])],
    refreshers: [forest.Build(atom_b(21), [StringValue("stale")])],
  )
}

fn stored_schema() -> schema.StoredSchema {
  let assert Ok(stored) = schema.stored_from_string(tree_schema)
  stored
}

fn point(x: Float, y: Float) -> TreeValue {
  ObjectValue("Point", [
    #("x", NumberValue(x)),
    #("y", NumberValue(y)),
  ])
}

fn root() -> TreeValue {
  ObjectValue("Root", [#("point", point(1.0, 2.0))])
}

fn initial_forest() -> forest.Forest {
  let view = revision("00000000-0000-4000-8000-000000000001")
  let assert Ok(state) = forest.new(view, stored_schema(), Some(root()))
  state
}

fn authored(revision: fluid_ids.StableId, operation: Edit) -> change.Changeset {
  let assert Ok(authored) =
    edit(stored_schema(), initial_forest(), revision, operation)
  authored
}

fn constraint_at(path: List(String), violated: Bool) -> change.Changeset {
  let visible = initial_forest()
  let assert Ok(target) = change.resolve_constraint(visible, path)
  let assert Ok(constrained) =
    change.add_node_exists_constraints(change.empty(), visible, [target])
  let data = change.to_data(constrained)
  let nodes =
    list.map(data.nodes, fn(entry) {
      case entry.1.node_exists_constraint {
        None -> entry
        Some(_) -> #(
          entry.0,
          change.NodeChange(
            ..entry.1,
            node_exists_constraint: Some(change.NodeExistsConstraint(violated)),
          ),
        )
      }
    })
  let assert Ok(constrained) =
    checked(
      change.ChangeData(
        ..data,
        nodes: nodes,
        constraint_violation_count: case violated {
          True -> 1
          False -> 0
        },
      ),
    )
  constrained
}

fn violate_constraints(constrained: change.Changeset) -> change.Changeset {
  let data = change.to_data(constrained)
  let nodes =
    list.map(data.nodes, fn(entry) {
      case entry.1.node_exists_constraint {
        None -> entry
        Some(_) -> #(
          entry.0,
          change.NodeChange(
            ..entry.1,
            node_exists_constraint: Some(change.NodeExistsConstraint(True)),
          ),
        )
      }
    })
  let assert Ok(violated) =
    checked(
      change.ChangeData(..data, nodes: nodes, constraint_violation_count: 1),
    )
  violated
}

fn constrained_nodes(value: change.Changeset) -> List(change.NodeChange) {
  change.to_data(value).nodes
  |> list.filter_map(fn(entry) {
    case
      entry.1.node_exists_constraint != None
      || entry.1.node_exists_constraint_on_revert != None
    {
      True -> Ok(entry.1)
      False -> Error(Nil)
    }
  })
}

pub fn shared_tree_change_empty_data_round_trips_test() {
  let empty = change.empty()
  change.to_data(empty) |> expect.to_equal(empty_data())
  let assert Ok(identity_order) = change.identity_order([])
  change.from_data(change.to_data(empty), identity_order)
  |> expect.to_equal(Ok(empty))
}

pub fn shared_tree_change_identifier_field_is_no_change_test() {
  let identifier = identifier_changeset()
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(None, None, identifier))
  forest.delta_data(delta).fields |> expect.to_equal([])
  let data = change.to_data(identifier)
  data.max_local_id |> expect.to_equal(-1)
  data.nodes |> expect.to_equal([])
  data.builds |> expect.to_equal([])

  let assert Ok(inverted) =
    change.invert(
      change.TaggedChange(None, None, identifier),
      False,
      revision_a(),
    )
  change.to_data(inverted).fields
  |> expect.to_equal([#("id", change.IdentifierField)])

  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(None, None, identifier),
      change.TaggedChange(None, None, identifier),
    ])
  change.to_data(composed).fields
  |> expect.to_equal([#("id", change.IdentifierField)])
}

pub fn shared_tree_change_identifier_field_composes_only_empty_generic_test() {
  let identifier = identifier_changeset()
  let empty_generic =
    checked(
      change.ChangeData(..empty_data(), fields: [
        #("id", change.GenericField([])),
      ]),
    )
    |> expect.to_be_ok()
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(None, None, identifier),
      change.TaggedChange(None, None, empty_generic),
    ])
  change.to_data(composed).fields
  |> expect.to_equal([#("id", change.IdentifierField)])

  let child = AtomId(None, 0)
  let concrete_generic =
    checked(
      change.ChangeData(
        ..empty_data(),
        max_local_id: 0,
        fields: [#("id", change.GenericField([#(0, child)]))],
        nodes: [#(child, node_change([]))],
        parents: [#(child, change.ParentField(None, "id"))],
      ),
    )
    |> expect.to_be_ok()
  let assert Error(_) =
    change.compose([
      change.TaggedChange(None, None, identifier),
      change.TaggedChange(None, None, concrete_generic),
    ])

  let value =
    checked(
      change.ChangeData(..empty_data(), fields: [
        #("id", change.ValueField(optional_field.FieldChange([], [], None))),
      ]),
    )
    |> expect.to_be_ok()
  let assert Error(_) =
    change.compose([
      change.TaggedChange(None, None, identifier),
      change.TaggedChange(None, None, value),
    ])
  Nil
}

pub fn shared_tree_change_identifier_field_rebases_as_no_change_test() {
  let identifier = identifier_changeset()
  let assert Ok(context) =
    change.rebase_context([
      change.RevisionInfo(revision_a(), None),
      change.RevisionInfo(revision_b(), None),
    ])
  let assert Ok(rebased) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, identifier),
      change.TaggedChange(Some(revision_b()), None, identifier),
      context,
    )
  change.to_data(rebased).fields
  |> expect.to_equal([#("id", change.IdentifierField)])
}

pub fn shared_tree_change_identifier_field_rejects_generic_rebase_test() {
  let identifier = identifier_changeset()
  let child = AtomId(None, 0)
  let concrete_generic =
    checked(
      change.ChangeData(
        ..empty_data(),
        max_local_id: 0,
        fields: [#("id", change.GenericField([#(0, child)]))],
        nodes: [#(child, node_change([]))],
        parents: [#(child, change.ParentField(None, "id"))],
      ),
    )
    |> expect.to_be_ok()
  let assert Ok(context) =
    change.rebase_context([
      change.RevisionInfo(revision_a(), None),
      change.RevisionInfo(revision_b(), None),
    ])
  let assert Error(_) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, identifier),
      change.TaggedChange(Some(revision_b()), None, concrete_generic),
      context,
    )
  let assert Error(_) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, concrete_generic),
      change.TaggedChange(Some(revision_b()), None, identifier),
      context,
    )
  Nil
}

pub fn shared_tree_change_identifier_field_preserves_atoms_across_transforms_test() {
  let authored =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let data = change.to_data(authored)
  let with_identifier =
    checked(
      change.ChangeData(..data, fields: [
        #("identifier", change.IdentifierField),
        ..data.fields
      ]),
    )
    |> expect.to_be_ok()

  let assert Ok(pruned) = change.prune(with_identifier)
  let pruned = change.to_data(pruned)
  pruned.max_local_id |> expect.to_equal(3)
  pruned.fields
  |> expect.to_equal([
    #("identifier", change.IdentifierField),
    #("rootFieldKey", change.GenericField([#(0, atom(3))])),
  ])
  pruned.nodes
  |> expect.to_equal([
    #(
      atom(2),
      node_change([
        #("x", change.ValueField(optional_field.set(False, atom(0), atom(1)))),
      ]),
    ),
    #(
      atom(3),
      node_change([
        #("point", change.GenericField([#(0, atom(2))])),
      ]),
    ),
  ])
  pruned.builds
  |> expect.to_equal([forest.Build(atom(0), [NumberValue(7.0)])])

  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Ok(#(replaced, mappings)) =
    change.replace_revisions_with_mapping(
      with_identifier,
      [Some(revision_a())],
      revision_c,
    )
  let replaced = change.to_data(replaced)
  replaced.max_local_id |> expect.to_equal(3)
  replaced.fields
  |> expect.to_equal([
    #("identifier", change.IdentifierField),
    #("rootFieldKey", change.GenericField([#(0, AtomId(Some(revision_c), 3))])),
  ])
  replaced.nodes
  |> expect.to_equal([
    #(
      AtomId(Some(revision_c), 2),
      node_change([
        #(
          "x",
          change.ValueField(optional_field.set(
            False,
            AtomId(Some(revision_c), 0),
            AtomId(Some(revision_c), 1),
          )),
        ),
      ]),
    ),
    #(
      AtomId(Some(revision_c), 3),
      node_change([
        #("point", change.GenericField([#(0, AtomId(Some(revision_c), 2))])),
      ]),
    ),
  ])
  replaced.builds
  |> expect.to_equal([
    forest.Build(AtomId(Some(revision_c), 0), [NumberValue(7.0)]),
  ])
  mappings
  |> expect.to_equal([
    #(atom(3), AtomId(Some(revision_c), 3)),
    #(atom(2), AtomId(Some(revision_c), 2)),
    #(atom(1), AtomId(Some(revision_c), 1)),
    #(atom(0), AtomId(Some(revision_c), 0)),
  ])
}

pub fn shared_tree_change_revision_replacement_prunes_obsolete_identity_order_test() {
  let authored =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let assert Ok(#(replaced, _)) =
    change.replace_revisions_preserving_aliases(
      authored,
      [Some(revision_a()), Some(revision_b())],
      revision_c(),
    )

  change.identity_revisions(replaced)
  |> expect.to_equal([
    revision_c(),
    revision("00000000-0000-4000-8000-0000000000d0"),
  ])
}

fn identifier_changeset() -> change.Changeset {
  checked(
    change.ChangeData(..empty_data(), fields: [#("id", change.IdentifierField)]),
  )
  |> expect.to_be_ok()
}

pub fn shared_tree_change_constraint_data_round_trips_test() -> Nil {
  let node =
    change.NodeChange(
      fields: [],
      node_exists_constraint: Some(change.NodeExistsConstraint(False)),
      node_exists_constraint_on_revert: None,
    )
  let data =
    change.ChangeData(
      ..empty_data(),
      fields: [#("root", change.GenericField([#(0, atom(1))]))],
      nodes: [#(atom(1), node)],
      parents: [#(atom(1), change.ParentField(None, "root"))],
      constraint_violation_count: 1,
    )
  let assert Ok(decoded) = change.from_data(data, test_identity_order())
  change.to_data(decoded) |> expect.to_equal(data)
  let _ =
    change.from_data(
      change.ChangeData(..empty_data(), constraint_violation_count: -1),
      test_identity_order(),
    )
    |> expect.to_be_error
  Nil
}

pub fn shared_tree_change_compose_preserves_and_deduplicates_constraints_test() {
  let constraint = constraint_at(["point"], False)
  let before =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let after = authored(revision_b(), SetField(["point", "y"], NumberValue(8.0)))
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, before),
      change.TaggedChange(None, None, constraint),
      change.TaggedChange(None, None, constraint),
      change.TaggedChange(Some(revision_b()), None, after),
    ])
  constrained_nodes(composed) |> list.length |> expect.to_equal(1)
  change.to_data(composed).constraint_violation_count |> expect.to_equal(0)
}

pub fn shared_tree_change_compose_keeps_valid_edit_after_violation_test() {
  let initial = initial_forest()
  let constrained_edit =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let assert Ok(target) = change.resolve_constraint(initial, ["point"])
  let assert Ok(constrained_edit) =
    change.add_node_exists_constraints(constrained_edit, initial, [target])
  let violated = violate_constraints(constrained_edit)
  let later = authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))

  let assert Ok(violated_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, violated))
  let assert Ok(after_violation) = forest.apply_delta(initial, violated_delta)
  let assert Ok(later_delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, later))
  let assert Ok(sequential) = forest.apply_delta(after_violation, later_delta)

  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, violated),
      change.TaggedChange(Some(revision_b()), None, later),
    ])
  let assert Ok(composed_delta) =
    change.into_delta(change.TaggedChange(None, None, composed))
  let assert Ok(composed_state) = forest.apply_delta(initial, composed_delta)

  forest.visible_root(composed_state)
  |> expect.to_equal(forest.visible_root(sequential))
  forest.visible_root(composed_state)
  |> expect.to_equal(
    Ok(
      Some(
        ObjectValue("Root", [
          #("point", point(1.0, 9.0)),
        ]),
      ),
    ),
  )

  let assert Ok(modular_singleton) =
    change.compose([change.TaggedChange(None, None, composed)])
  change.to_data(modular_singleton).constraint_violation_count
  |> expect.to_equal(0)
  constrained_nodes(modular_singleton)
  |> list.map(fn(node) { node.node_exists_constraint })
  |> expect.to_equal([Some(change.NodeExistsConstraint(True))])

  let assert Ok(untagged_singleton) =
    shared_change.compose([
      shared_change.TaggedChange(None, None, shared_change.from_data(composed)),
    ])
  let assert [shared_change.DataChange(unchanged)] =
    shared_change.to_changes(untagged_singleton)
  unchanged |> expect.to_equal(composed)

  let original = revision("00000000-0000-4000-8000-0000000000d0")
  let unmaterialized_data =
    change.ChangeData(..change.to_data(composed), revisions: [])
  let assert Ok(unmaterialized) = checked(unmaterialized_data)
  let assert Ok(singleton) =
    shared_change.compose([
      shared_change.TaggedChange(
        Some(revision_c()),
        Some(original),
        shared_change.from_data(unmaterialized),
      ),
    ])
  let assert [shared_change.DataChange(recomposed)] =
    shared_change.to_changes(singleton)
  change.to_data(recomposed)
  |> expect.to_equal(
    change.ChangeData(..unmaterialized_data, revisions: [
      change.RevisionInfo(revision_c(), Some(original)),
      change.RevisionInfo(original, None),
    ]),
  )
  let assert Ok(recomposed_delta) =
    change.into_delta(change.TaggedChange(None, None, recomposed))
  let assert Ok(recomposed_state) =
    forest.apply_delta(initial, recomposed_delta)
  forest.visible_root(recomposed_state)
  |> expect.to_equal(forest.visible_root(sequential))
}

pub fn shared_tree_change_compose_singleton_preserves_constraint_accounting_test() {
  let visible = initial_forest()
  let assert Ok(root_target) = change.resolve_constraint(visible, [])
  let assert Ok(point_target) = change.resolve_constraint(visible, ["point"])
  let assert Ok(constrained) =
    change.add_node_exists_constraints(change.empty(), visible, [
      root_target,
      point_target,
    ])
  let data = change.to_data(constrained)
  let nodes =
    list.map(data.nodes, fn(entry) {
      case entry.1.node_exists_constraint {
        None -> entry
        Some(_) -> #(
          entry.0,
          change.NodeChange(
            ..entry.1,
            node_exists_constraint: Some(change.NodeExistsConstraint(True)),
          ),
        )
      }
    })
  let assert Ok(constrained) =
    checked(
      change.ChangeData(..data, nodes: nodes, constraint_violation_count: 0),
    )
  let assert Ok(composed) =
    change.compose([change.TaggedChange(None, None, constrained)])
  constrained_nodes(composed) |> list.length |> expect.to_equal(2)
  change.to_data(composed).constraint_violation_count |> expect.to_equal(0)
}

pub fn shared_tree_change_invert_exchanges_constraint_kinds_test() {
  let constrained = constraint_at(["point"], False)
  let data = change.to_data(constrained)
  let nodes =
    list.map(data.nodes, fn(entry) {
      case entry.1.node_exists_constraint {
        None -> entry
        Some(_) -> #(
          entry.0,
          change.NodeChange(
            ..entry.1,
            node_exists_constraint_on_revert: Some(change.NodeExistsConstraint(
              True,
            )),
          ),
        )
      }
    })
  let assert Ok(constrained) = checked(change.ChangeData(..data, nodes: nodes))
  let assert Ok(inverse) =
    change.invert(
      change.TaggedChange(None, None, constrained),
      False,
      revision_c(),
    )
  let assert [node] = constrained_nodes(inverse)
  node.node_exists_constraint
  |> expect.to_equal(Some(change.NodeExistsConstraint(False)))
  node.node_exists_constraint_on_revert
  |> expect.to_equal(Some(change.NodeExistsConstraint(False)))
  change.to_data(inverse).constraint_violation_count |> expect.to_equal(0)
}

pub fn shared_tree_change_constraint_free_algebra_stays_constraint_free_test() {
  let authored =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let assert Ok(composed) =
    change.compose([change.TaggedChange(Some(revision_a()), None, authored)])
  let assert Ok(inverse) =
    change.invert(
      change.TaggedChange(Some(revision_a()), None, authored),
      False,
      revision_c(),
    )
  constrained_nodes(composed) |> expect.to_equal([])
  constrained_nodes(inverse) |> expect.to_equal([])
  change.to_data(composed).constraint_violation_count |> expect.to_equal(0)
  change.to_data(inverse).constraint_violation_count |> expect.to_equal(0)
}

pub fn shared_tree_change_violated_constraint_suppresses_field_delta_test() {
  let visible = initial_forest()
  let assert Ok(target) = change.resolve_constraint(visible, ["point"])
  let authored =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let assert Ok(constrained) =
    change.add_node_exists_constraints(authored, visible, [target])
  let data = change.to_data(constrained)
  let nodes =
    list.map(data.nodes, fn(entry) {
      case entry.1.node_exists_constraint {
        None -> entry
        Some(_) -> #(
          entry.0,
          change.NodeChange(
            ..entry.1,
            node_exists_constraint: Some(change.NodeExistsConstraint(True)),
          ),
        )
      }
    })
  let assert Ok(violated) =
    checked(
      change.ChangeData(
        ..data,
        nodes: nodes,
        refreshers: data.builds,
        constraint_violation_count: 1,
      ),
    )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, violated))
  let delta = forest.delta_data(delta)
  delta.fields |> expect.to_equal([])
  delta.global |> expect.to_equal([])
  delta.rename |> expect.to_equal([])
  delta.build |> expect.to_equal(data.builds)
  delta.refreshers |> expect.to_equal(data.builds)
  expect.to_be_false(change.to_data(violated).fields == [])
  change.to_data(violated).constraint_violation_count |> expect.to_equal(1)
}

pub fn shared_tree_change_identity_order_rejects_invalid_entries_test() {
  let too_large = 9_007_199_254_740_991 + 1
  let assert Error(InvalidHistory(_)) =
    change.identity_order([#(revision_a(), too_large)])
  let assert Error(InvalidHistory(_)) =
    change.identity_order([
      #(revision_a(), 4),
      #(revision_a(), 5),
    ])
  let assert Error(InvalidHistory(_)) =
    change.identity_order([
      #(revision_a(), 4),
      #(revision_b(), 4),
    ])
  change.identity_order([
    #(revision_a(), -9_007_199_254_740_991),
    #(revision_b(), 9_007_199_254_740_991),
  ])
  |> expect.to_be_ok
  Nil
}

pub fn shared_tree_change_from_data_requires_identity_order_test() {
  let data =
    change.ChangeData(
      ..empty_data(),
      fields: [#("root", change.GenericField([#(0, atom(1))]))],
      nodes: [#(atom(1), node_change([]))],
      parents: [#(atom(1), change.ParentField(None, "root"))],
    )
  let assert Ok(identity_order) = change.identity_order([])
  let assert Error(InvalidHistory(_)) = change.from_data(data, identity_order)
  Nil
}

pub fn shared_tree_change_identity_order_sorts_anonymous_first_test() {
  let anonymous = AtomId(None, 1)
  let stable = atom(1)
  let assert Ok(identity_order) = change.identity_order([#(revision_a(), 4)])
  let assert Ok(parsed) =
    change.from_data(
      change.ChangeData(..empty_data(), builds: [
        forest.Build(stable, [NumberValue(2.0)]),
        forest.Build(anonymous, [NumberValue(1.0)]),
      ]),
      identity_order,
    )
  change.to_data(parsed).builds
  |> expect.to_equal([
    forest.Build(anonymous, [NumberValue(1.0)]),
    forest.Build(stable, [NumberValue(2.0)]),
  ])
}

pub fn shared_tree_change_edit_requires_identity_order_test() {
  let assert Ok(identity_order) = change.identity_order([])
  let assert Error(InvalidHistory(_)) =
    change.edit(
      stored_schema(),
      initial_forest(),
      revision_a(),
      SetField(["point", "x"], NumberValue(7.0)),
      identity_order,
    )
  Nil
}

pub fn shared_tree_change_compose_rejects_conflicting_identity_orders_test() {
  let assert Ok(first_order) = change.identity_order([#(revision_a(), 4)])
  let assert Ok(conflicting_revision_order) =
    change.identity_order([#(revision_a(), 5)])
  let assert Ok(conflicting_key_order) =
    change.identity_order([#(revision_b(), 4)])
  let assert Ok(first) = change.from_data(empty_data(), first_order)
  let assert Ok(conflicting_revision) =
    change.from_data(empty_data(), conflicting_revision_order)
  let assert Ok(conflicting_key) =
    change.from_data(empty_data(), conflicting_key_order)

  let assert Error(InvalidHistory(_)) =
    change.compose([
      change.TaggedChange(None, None, first),
      change.TaggedChange(None, None, conflicting_revision),
    ])
  let assert Error(InvalidHistory(_)) =
    change.compose([
      change.TaggedChange(None, None, first),
      change.TaggedChange(None, None, conflicting_key),
    ])
  Nil
}

pub fn shared_tree_change_with_identity_order_preserves_existing_context_test() {
  let assert Ok(initial_order) =
    change.identity_order([#(revision_a(), 1), #(revision_b(), 2)])
  let assert Ok(extension) =
    change.identity_order([#(revision_a(), 1), #(revision_c(), 3)])
  let assert Ok(remapped_existing) = change.identity_order([#(revision_b(), 4)])
  let assert Ok(initial) = change.from_data(empty_data(), initial_order)
  let assert Ok(extended) = change.with_identity_order(initial, extension)
  let assert Error(InvalidHistory(_)) =
    change.with_identity_order(extended, remapped_existing)
  Nil
}

pub fn shared_tree_change_invert_uses_explicit_nonlexical_identity_order_test() {
  let a = nonlexical_a()
  let b = nonlexical_b()
  let inverse_revision = revision_c()
  let a_atom = fn(local_id) { AtomId(Some(a), local_id) }
  let b_atom = fn(local_id) { AtomId(Some(b), local_id) }
  let left_data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 3,
      revisions: [change.RevisionInfo(a, None)],
      fields: [
        #("rootFieldKey", change.GenericField([#(0, a_atom(3))])),
      ],
      nodes: [
        #(
          a_atom(2),
          node_change([
            #(
              "x",
              change.ValueField(optional_field.set(False, a_atom(0), a_atom(1))),
            ),
          ]),
        ),
        #(
          a_atom(3),
          node_change([
            #("left", change.GenericField([#(0, a_atom(2))])),
          ]),
        ),
      ],
      parents: [
        #(a_atom(2), change.ParentField(Some(a_atom(3)), "left")),
        #(a_atom(3), change.ParentField(None, "rootFieldKey")),
      ],
      builds: [forest.Build(a_atom(0), [NumberValue(7.0)])],
    )
  let right_data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 3,
      revisions: [change.RevisionInfo(b, None)],
      fields: [
        #("rootFieldKey", change.GenericField([#(0, b_atom(3))])),
      ],
      nodes: [
        #(
          b_atom(2),
          node_change([
            #(
              "x",
              change.ValueField(optional_field.set(False, b_atom(0), b_atom(1))),
            ),
          ]),
        ),
        #(
          b_atom(3),
          node_change([
            #("right", change.GenericField([#(0, b_atom(2))])),
          ]),
        ),
      ],
      parents: [
        #(b_atom(2), change.ParentField(Some(b_atom(3)), "right")),
        #(b_atom(3), change.ParentField(None, "rootFieldKey")),
      ],
      builds: [forest.Build(b_atom(0), [NumberValue(8.0)])],
    )
  let assert Ok(left_order) =
    change.identity_order([
      #(inverse_revision, 6),
      #(a, 1033),
    ])
  let assert Ok(right_order) =
    change.identity_order([
      #(inverse_revision, 6),
      #(b, 520),
    ])
  let assert Ok(left) = change.from_data(left_data, left_order)
  let assert Ok(right) = change.from_data(right_data, right_order)
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(a), None, left),
      change.TaggedChange(Some(b), None, right),
    ])
  let assert Ok(inverse) =
    change.invert(
      change.TaggedChange(None, None, composed),
      False,
      inverse_revision,
    )
  let inverse = change.to_data(inverse)
  inverse.max_local_id |> expect.to_equal(9)
  let assert [
    #(
      b_node,
      change.NodeChange(
        fields: [
          #(
            "x",
            change.ValueField(optional_field.FieldChange(
              [],
              [],
              Some(optional_field.Replacement(
                False,
                Some(optional_field.Detached(b_source)),
                b_detach,
              )),
            )),
          ),
        ],
        ..,
      ),
    ),
    #(
      a_node,
      change.NodeChange(
        fields: [
          #(
            "x",
            change.ValueField(optional_field.FieldChange(
              [],
              [],
              Some(optional_field.Replacement(
                False,
                Some(optional_field.Detached(a_source)),
                a_detach,
              )),
            )),
          ),
        ],
        ..,
      ),
    ),
    _,
  ] = inverse.nodes
  b_node |> expect.to_equal(b_atom(2))
  b_source |> expect.to_equal(b_atom(1))
  b_detach |> expect.to_equal(AtomId(Some(inverse_revision), 8))
  a_node |> expect.to_equal(a_atom(2))
  a_source |> expect.to_equal(a_atom(1))
  a_detach |> expect.to_equal(AtomId(Some(inverse_revision), 9))
  Nil
}

pub fn shared_tree_change_rejects_duplicate_tables_and_generic_indices_test() {
  let field = change.GenericField([#(0, atom(1))])
  let node = node_change([])
  [
    change.ChangeData(..empty_data(), fields: [
      #("root", field),
      #("root", field),
    ]),
    change.ChangeData(..empty_data(), nodes: [
      #(atom(1), node),
      #(atom(1), node),
    ]),
    change.ChangeData(..empty_data(), fields: [
      #("root", change.GenericField([#(1, atom(1))])),
    ]),
  ]
  |> list.each(fn(data) {
    let assert Error(CorruptData(_, _)) = checked(data)
    Nil
  })
}

pub fn shared_tree_change_rejects_alias_and_rollback_cycles_test() {
  let alias_cycle =
    change.ChangeData(..empty_data(), aliases: [
      #(atom(1), atom(2)),
      #(atom(2), atom(1)),
    ])
  let assert Error(CorruptData(_, _)) = checked(alias_cycle)

  let rollback_cycle =
    change.ChangeData(..empty_data(), revisions: [
      change.RevisionInfo(revision_a(), Some(revision_b())),
      change.RevisionInfo(revision_b(), Some(revision_a())),
    ])
  let assert Error(InvalidHistory(_)) = checked(rollback_cycle)
  Nil
}

pub fn shared_tree_change_accepts_unused_alias_chain_and_safe_boundary_test() {
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 9_007_199_254_740_991,
      aliases: [#(atom(1), atom(2)), #(atom(2), atom(3))],
    )
  let assert Ok(parsed) = checked(data)
  change.to_data(parsed) |> expect.to_equal(data)

  change.rebase_context([
    change.RevisionInfo(revision_a(), None),
    change.RevisionInfo(revision_b(), Some(revision_a())),
  ])
  |> expect.to_be_ok
  Nil
}

pub fn shared_tree_change_validates_concrete_field_changes_test() {
  let invalid =
    optional_field.FieldChange([#(AtomId(None, -1), atom(1))], [], None)
  let data =
    change.ChangeData(..empty_data(), fields: [
      #("root", change.ValueField(invalid)),
    ])
  let assert Error(CorruptData(_, _)) = checked(data)
  Nil
}

pub fn shared_tree_change_rejects_duplicate_detached_ranges_test() {
  let build = forest.Build(atom(10), [NumberValue(1.0)])
  let data = change.ChangeData(..empty_data(), builds: [build, build])
  let assert Error(CorruptData(_, _)) = checked(data)
  Nil
}

pub fn shared_tree_change_rejects_missing_and_multiply_owned_nodes_test() {
  let missing =
    change.ChangeData(..empty_data(), fields: [
      #("root", change.GenericField([#(0, atom(1))])),
    ])
  let assert Error(CorruptData(_, _)) = checked(missing)

  let child = change.GenericField([#(0, atom(1))])
  let multiply_owned =
    change.ChangeData(
      ..empty_data(),
      fields: [#("left", child), #("right", child)],
      nodes: [#(atom(1), node_change([]))],
      parents: [#(atom(1), change.ParentField(None, "left"))],
    )
  let assert Error(CorruptData(_, _)) = checked(multiply_owned)
  Nil
}

pub fn shared_tree_change_rejects_alias_keyed_node_tables_test() {
  let alias = #(atom(1), atom(2))
  let node_keyed_by_alias =
    change.ChangeData(
      ..empty_data(),
      fields: [#("root", change.GenericField([#(0, atom(2))]))],
      nodes: [#(atom(1), node_change([]))],
      parents: [#(atom(1), change.ParentField(None, "root"))],
      aliases: [alias],
    )
  let assert Error(CorruptData("node changes", _)) =
    checked(node_keyed_by_alias)

  let parent_keyed_by_alias =
    change.ChangeData(
      ..empty_data(),
      fields: [#("root", change.GenericField([#(0, atom(2))]))],
      nodes: [#(atom(2), node_change([]))],
      parents: [#(atom(1), change.ParentField(None, "root"))],
      aliases: [alias],
    )
  let assert Error(CorruptData("node parents", _)) =
    checked(parent_keyed_by_alias)
  Nil
}

pub fn shared_tree_change_accepts_alias_bearing_nested_graph_test() {
  let root =
    change.OptionalField(optional_field.FieldChange(
      [],
      [#(optional_field.Active, atom_b(4))],
      None,
    ))
  let nested =
    change.OptionalField(optional_field.FieldChange(
      [],
      [#(optional_field.Active, atom(5))],
      None,
    ))
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 5,
      revisions: [change.RevisionInfo(revision_a(), None)],
      fields: [#("root", root)],
      nodes: [
        #(atom(4), node_change([#("child", nested)])),
        #(atom(5), node_change([])),
      ],
      parents: [
        #(atom(4), change.ParentField(None, "root")),
        #(atom(5), change.ParentField(Some(atom(4)), "child")),
      ],
      aliases: [#(atom_b(4), atom(4))],
    )
  let assert Ok(parsed) = checked(data)
  change.to_data(parsed) |> expect.to_equal(data)
}

pub fn shared_tree_change_allows_missing_rollback_target_metadata_test() {
  let revisions = [change.RevisionInfo(revision_b(), Some(revision_a()))]
  change.rebase_context(revisions) |> expect.to_be_ok
  Nil
}

pub fn shared_tree_change_nested_leaf_edit_builds_complete_delta_test() {
  let initial = initial_forest()
  let assert Ok(authored) =
    edit(
      stored_schema(),
      initial,
      revision_a(),
      SetField(["point", "x"], NumberValue(7.0)),
    )
  let expected =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 3,
      revisions: [change.RevisionInfo(revision_a(), None)],
      fields: [
        #("rootFieldKey", change.GenericField([#(0, atom(3))])),
      ],
      nodes: [
        #(
          atom(2),
          node_change([
            #(
              "x",
              change.ValueField(optional_field.set(False, atom(0), atom(1))),
            ),
          ]),
        ),
        #(
          atom(3),
          node_change([
            #("point", change.GenericField([#(0, atom(2))])),
          ]),
        ),
      ],
      parents: [
        #(atom(2), change.ParentField(Some(atom(3)), "point")),
        #(atom(3), change.ParentField(None, "rootFieldKey")),
      ],
      builds: [forest.Build(atom(0), [NumberValue(7.0)])],
    )
  change.to_data(authored) |> expect.to_equal(expected)

  let tagged = change.TaggedChange(Some(revision_a()), None, authored)
  let assert Ok(delta) = change.into_delta(tagged)
  forest.delta_data(delta)
  |> expect.to_equal(
    forest.DeltaData(
      latest_revision: Some(revision_a()),
      fields: [
        #(
          "rootFieldKey",
          forest.FieldDelta([
            forest.Mark(1, None, None, [
              #(
                "point",
                forest.FieldDelta([
                  forest.Mark(1, None, None, [
                    #(
                      "x",
                      forest.FieldDelta([
                        forest.Mark(1, Some(atom(0)), Some(atom(1)), []),
                      ]),
                    ),
                  ]),
                ]),
              ),
            ]),
          ]),
        ),
      ],
      build: [forest.Build(atom(0), [NumberValue(7.0)])],
      refreshers: [],
      global: [],
      rename: [],
      destroy: [],
    ),
  )

  let assert Ok(updated) = forest.apply_delta(initial, delta)
  forest.read(updated, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(7.0))))
  forest.read(initial, ["point", "x"])
  |> expect.to_equal(Ok(Some(NumberValue(1.0))))
}

pub fn shared_tree_change_optional_edit_uses_detach_then_fill_ids_test() {
  let initial = initial_forest()
  let assert Ok(set) =
    edit(
      stored_schema(),
      initial,
      revision_a(),
      SetField(["note"], StringValue("present")),
    )
  let set_data = change.to_data(set)
  set_data.max_local_id |> expect.to_equal(2)
  set_data.builds
  |> expect.to_equal([forest.Build(atom(1), [StringValue("present")])])
  set_data.nodes
  |> expect.to_equal([
    #(
      atom(2),
      node_change([
        #(
          "note",
          change.OptionalField(optional_field.set(True, atom(1), atom(0))),
        ),
      ]),
    ),
  ])

  let assert Ok(clear) =
    edit(stored_schema(), initial, revision_a(), ClearField(["note"]))
  let clear_data = change.to_data(clear)
  clear_data.max_local_id |> expect.to_equal(1)
  clear_data.builds |> expect.to_equal([])
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, clear))
  forest.delta_data(delta).fields
  |> expect.to_equal([
    #("rootFieldKey", forest.FieldDelta([forest.Mark(1, None, None, [])])),
  ])
}

pub fn shared_tree_change_optional_root_set_and_clear_test() {
  let optional_schema =
    string.replace(
      tree_schema,
      "\"root\":{\"kind\":\"Value\"",
      "\"root\":{\"kind\":\"Optional\"",
    )
  let assert Ok(stored) = schema.stored_from_string(optional_schema)
  let view = revision("00000000-0000-4000-8000-000000000002")
  let assert Ok(empty_root) = forest.new(view, stored, None)
  let assert Ok(set) =
    edit(stored, empty_root, revision_a(), SetField([], root()))
  change.to_data(set).fields
  |> expect.to_equal([
    #(
      "rootFieldKey",
      change.OptionalField(optional_field.set(True, atom(1), atom(0))),
    ),
  ])
  let assert Ok(set_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, set))
  let assert Ok(with_root) = forest.apply_delta(empty_root, set_delta)
  forest.visible_root(with_root) |> expect.to_equal(Ok(Some(root())))

  let assert Ok(clear) = edit(stored, with_root, revision_b(), ClearField([]))
  let assert Ok(clear_delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, clear))
  let assert Ok(cleared) = forest.apply_delta(with_root, clear_delta)
  forest.visible_root(cleared) |> expect.to_equal(Ok(None))
}

pub fn shared_tree_change_rejects_invalid_edit_paths_and_values_test() {
  let initial = initial_forest()
  [
    ClearField([]),
    ClearField(["point"]),
    SetField(["note", "child"], StringValue("x")),
    SetField(["point", "x", "child"], NumberValue(3.0)),
    SetField(["unknown"], NumberValue(3.0)),
    SetField(["point"], ObjectValue("Point", [])),
    SetField(["note"], NullValue),
  ]
  |> list.each(fn(operation) {
    let assert Error(InvalidEdit(_, _)) =
      edit(stored_schema(), initial, revision_a(), operation)
    Nil
  })
}

pub fn shared_tree_change_root_field_key_child_is_not_root_path_test() {
  let source =
    "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"Root\":{\"kind\":{\"object\":{\"rootFieldKey\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Root\"]}}"
  let assert Ok(stored) = schema.stored_from_string(source)
  let view = revision("00000000-0000-4000-8000-000000000002")
  let initial_value = ObjectValue("Root", [#("rootFieldKey", NumberValue(1.0))])
  let assert Ok(initial) = forest.new(view, stored, Some(initial_value))
  let assert Ok(authored) =
    edit(
      stored,
      initial,
      revision_a(),
      SetField(["rootFieldKey"], NumberValue(2.0)),
    )
  change.to_data(authored)
  |> expect.to_equal(
    change.ChangeData(
      ..empty_data(),
      max_local_id: 2,
      revisions: [change.RevisionInfo(revision_a(), None)],
      fields: [
        #("rootFieldKey", change.GenericField([#(0, atom(2))])),
      ],
      nodes: [
        #(
          atom(2),
          node_change([
            #(
              "rootFieldKey",
              change.ValueField(optional_field.set(False, atom(0), atom(1))),
            ),
          ]),
        ),
      ],
      parents: [
        #(atom(2), change.ParentField(None, "rootFieldKey")),
      ],
      builds: [forest.Build(atom(0), [NumberValue(2.0)])],
    ),
  )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
  let assert Ok(updated) = forest.apply_delta(initial, delta)
  forest.read(updated, ["rootFieldKey"])
  |> expect.to_equal(Ok(Some(NumberValue(2.0))))
}

pub fn shared_tree_change_parent_replacement_retains_old_node_test() {
  let initial = initial_forest()
  let assert Ok(old_point) = forest.locate(initial, ["point"])
  let assert Ok(authored) =
    edit(
      stored_schema(),
      initial,
      revision_a(),
      SetField(["point"], point(10.0, 20.0)),
    )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
  let assert Ok(updated) = forest.apply_delta(initial, delta)
  let assert Ok(new_point) = forest.locate(updated, ["point"])
  expect.to_equal(new_point == old_point, False)
  forest.is_attached(updated, old_point) |> expect.to_equal(Ok(False))
  forest.read_node(updated, old_point) |> expect.to_equal(Ok(point(1.0, 2.0)))
  forest.locate_detached(updated, atom(1)) |> expect.to_equal(Ok(old_point))
}

pub fn shared_tree_change_missing_build_fails_without_mutating_forest_test() {
  let initial = initial_forest()
  let assert Ok(authored) =
    edit(
      stored_schema(),
      initial,
      revision_a(),
      SetField(["point"], point(10.0, 20.0)),
    )
  let data = change.to_data(authored)
  let assert Ok(incomplete) = checked(change.ChangeData(..data, builds: []))
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, incomplete))
  let assert Error(CorruptData(_, _)) = forest.apply_delta(initial, delta)
  forest.visible_root(initial) |> expect.to_equal(Ok(Some(root())))
}

pub fn shared_tree_change_delta_collects_global_rename_and_detached_data_test() {
  let detached = atom(20)
  let node = atom(30)
  let field =
    change.ValueField(optional_field.FieldChange(
      [#(atom(10), atom(11))],
      [#(optional_field.Detached(detached), node)],
      None,
    ))
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 30,
      fields: [#("root", field)],
      nodes: [#(node, node_change([]))],
      parents: [#(node, change.ParentField(None, "root"))],
      builds: [forest.Build(atom(40), [NumberValue(4.0)])],
      destroys: [forest.Destroy(atom(50), 1)],
      refreshers: [forest.Build(atom(60), [NumberValue(6.0)])],
    )
  let assert Ok(authored) = checked(data)
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
  forest.delta_data(delta)
  |> expect.to_equal(
    forest.DeltaData(
      latest_revision: Some(revision_a()),
      fields: [],
      build: [forest.Build(atom(40), [NumberValue(4.0)])],
      refreshers: [forest.Build(atom(60), [NumberValue(6.0)])],
      global: [forest.DetachedChange(detached, [])],
      rename: [forest.Rename(atom(10), atom(11), 1)],
      destroy: [forest.Destroy(atom(50), 1)],
    ),
  )
}

pub fn shared_tree_change_sequence_delta_collects_child_global_and_rename_test() {
  let detached = atom(20)
  let child = atom(30)
  let nested = atom(31)
  let assert Ok(sequence) = sequence_field.build_child_changes([#(2, child)])
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 31,
      fields: [#("root", change.SequenceField(sequence))],
      nodes: [
        #(
          child,
          node_change([
            #(
              "nested",
              change.OptionalField(optional_field.FieldChange(
                [#(atom(10), atom(11))],
                [#(optional_field.Detached(detached), nested)],
                None,
              )),
            ),
          ]),
        ),
        #(nested, node_change([])),
      ],
      parents: [
        #(child, change.ParentField(None, "root")),
        #(nested, change.ParentField(Some(child), "nested")),
      ],
    )
  let assert Ok(authored) = checked(data)
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
  let delta = forest.delta_data(delta)
  delta.global
  |> expect.to_equal([forest.DetachedChange(detached, [])])
  delta.rename
  |> expect.to_equal([forest.Rename(atom(10), atom(11), 1)])
}

pub fn shared_tree_change_delta_orders_nested_globals_child_first_test() {
  let outer = atom(10)
  let inner = atom(20)
  let outer_node = atom(30)
  let inner_node = atom(40)
  let data =
    change.ChangeData(
      ..empty_data(),
      fields: [
        #(
          "root",
          change.OptionalField(optional_field.FieldChange(
            [],
            [#(optional_field.Detached(outer), outer_node)],
            None,
          )),
        ),
      ],
      nodes: [
        #(
          outer_node,
          node_change([
            #(
              "inner",
              change.OptionalField(optional_field.FieldChange(
                [],
                [#(optional_field.Detached(inner), inner_node)],
                None,
              )),
            ),
          ]),
        ),
        #(inner_node, node_change([])),
      ],
      parents: [
        #(outer_node, change.ParentField(None, "root")),
        #(inner_node, change.ParentField(Some(outer_node), "inner")),
      ],
      refreshers: [
        forest.Build(outer, [point(1.0, 2.0)]),
        forest.Build(inner, [NumberValue(3.0)]),
      ],
    )
  let assert Ok(authored) = checked(data)
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
  forest.delta_data(delta).global
  |> expect.to_equal([
    forest.DetachedChange(inner, []),
    forest.DetachedChange(outer, []),
  ])

  let assert Ok(updated) = forest.apply_delta(initial_forest(), delta)
  let assert Ok(exported) = forest.export_data(updated)
  let assert [outer_entry, inner_entry] = exported.detached
  outer_entry.id |> expect.to_equal(outer)
  outer_entry.forest_root_id |> expect.to_equal(1)
  inner_entry.id |> expect.to_equal(inner)
  inner_entry.forest_root_id |> expect.to_equal(0)
}

pub fn shared_tree_change_compose_nested_edits_matches_sequential_test() {
  let first = authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let second =
    authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
    ])
  let data = change.to_data(composed)
  data.max_local_id |> expect.to_equal(3)
  data.revisions
  |> expect.to_equal([
    change.RevisionInfo(revision_a(), None),
    change.RevisionInfo(revision_b(), None),
  ])
  data.aliases
  |> expect.to_equal([
    #(atom_b(2), atom(2)),
    #(atom_b(3), atom(3)),
  ])
  data.fields
  |> expect.to_equal([
    #("rootFieldKey", change.GenericField([#(0, atom(3))])),
  ])
  data.nodes
  |> expect.to_equal([
    #(
      atom(2),
      node_change([
        #("x", change.ValueField(optional_field.set(False, atom(0), atom(1)))),
        #(
          "y",
          change.ValueField(optional_field.set(False, atom_b(0), atom_b(1))),
        ),
      ]),
    ),
    #(
      atom(3),
      node_change([
        #("point", change.GenericField([#(0, atom(2))])),
      ]),
    ),
  ])

  let initial = initial_forest()
  let assert Ok(first_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, first))
  let assert Ok(after_first) = forest.apply_delta(initial, first_delta)
  let assert Ok(second_delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, second))
  let assert Ok(sequential) = forest.apply_delta(after_first, second_delta)
  let assert Ok(composed_delta) =
    change.into_delta(change.TaggedChange(None, None, composed))
  let assert Ok(composed_state) = forest.apply_delta(initial, composed_delta)
  forest.visible_root(composed_state)
  |> expect.to_equal(forest.visible_root(sequential))
  let assert Ok(composed_x) = forest.locate_detached(composed_state, atom(1))
  let assert Ok(sequential_x) = forest.locate_detached(sequential, atom(1))
  forest.read_node(composed_state, composed_x)
  |> expect.to_equal(forest.read_node(sequential, sequential_x))
  let assert Ok(composed_y) = forest.locate_detached(composed_state, atom_b(1))
  let assert Ok(sequential_y) = forest.locate_detached(sequential, atom_b(1))
  forest.read_node(composed_state, composed_y)
  |> expect.to_equal(forest.read_node(sequential, sequential_y))
}

pub fn shared_tree_change_compose_uses_balanced_alias_order_test() {
  let first = authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let second =
    authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let revision_d = revision("00000000-0000-4000-8000-0000000000d0")
  let third = authored(revision_c, SetField(["point"], point(10.0, 20.0)))
  let fourth = authored(revision_d, SetField(["note"], StringValue("present")))

  let assert Ok(three) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
      change.TaggedChange(Some(revision_c), None, third),
    ])
  change.to_data(three).aliases
  |> expect.to_equal([
    #(atom_b(2), atom(2)),
    #(atom_b(3), atom(3)),
    #(AtomId(Some(revision_c), 2), atom_b(3)),
  ])

  let assert Ok(four) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
      change.TaggedChange(Some(revision_c), None, third),
      change.TaggedChange(Some(revision_d), None, fourth),
    ])
  change.to_data(four).aliases
  |> expect.to_equal([
    #(atom_b(2), atom(2)),
    #(atom_b(3), atom(3)),
    #(AtomId(Some(revision_c), 2), atom(3)),
    #(AtomId(Some(revision_d), 2), AtomId(Some(revision_c), 2)),
  ])
}

pub fn shared_tree_change_replace_revisions_remaps_collisions_test() {
  let first = authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let second =
    authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
    ])
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Ok(replaced) =
    change.replace_revisions(
      composed,
      [Some(revision_a()), Some(revision_b())],
      revision_c,
    )
  let data = change.to_data(replaced)
  data.max_local_id |> expect.to_equal(3)
  data.revisions
  |> expect.to_equal([change.RevisionInfo(revision_c, None)])
  data.aliases |> expect.to_equal([])
  data.fields
  |> expect.to_equal([
    #("rootFieldKey", change.GenericField([#(0, AtomId(Some(revision_c), 3))])),
  ])
  let assert [
    #(
      AtomId(Some(revision_c), 2),
      change.NodeChange(fields: [#("x", x), #("y", y)], ..),
    ),
    _,
  ] = data.nodes
  x
  |> expect.to_equal(
    change.ValueField(optional_field.set(
      False,
      AtomId(Some(revision_c), 0),
      AtomId(Some(revision_c), 1),
    )),
  )
  y
  |> expect.to_equal(
    change.ValueField(optional_field.set(
      False,
      AtomId(Some(revision_c), 5),
      AtomId(Some(revision_c), 4),
    )),
  )
  data.builds
  |> expect.to_equal([
    forest.Build(AtomId(Some(revision_c), 0), [NumberValue(7.0)]),
    forest.Build(AtomId(Some(revision_c), 5), [NumberValue(9.0)]),
  ])
}

pub fn shared_tree_change_replace_revisions_refuses_dangling_alias_test() {
  let root_id = atom(4)
  let alias = atom_b(4)
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 4,
      fields: [#("root", change.GenericField([#(0, alias)]))],
      nodes: [#(root_id, node_change([]))],
      parents: [#(root_id, change.ParentField(None, "root"))],
      aliases: [#(alias, root_id)],
    )
  let assert Ok(authored) = checked(data)
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Error(CorruptData(_, _)) =
    change.replace_revisions(
      authored,
      [Some(revision_a()), Some(revision_b())],
      revision_c,
    )
  change.to_data(authored) |> expect.to_equal(data)
}

pub fn shared_tree_change_prune_keeps_unused_aliases_test() {
  let leaf = atom(2)
  let root_id = atom(3)
  let alias = atom_b(3)
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 3,
      fields: [#("root", change.GenericField([#(0, alias)]))],
      nodes: [
        #(leaf, node_change([#("empty", change.GenericField([]))])),
        #(
          root_id,
          node_change([
            #("child", change.GenericField([#(0, leaf)])),
          ]),
        ),
      ],
      parents: [
        #(leaf, change.ParentField(Some(root_id), "child")),
        #(root_id, change.ParentField(None, "root")),
      ],
      aliases: [#(alias, root_id)],
    )
  let assert Ok(authored) = checked(data)
  let assert Ok(pruned) = change.prune(authored)
  let pruned = change.to_data(pruned)
  pruned.fields |> expect.to_equal([])
  pruned.nodes |> expect.to_equal([])
  pruned.parents |> expect.to_equal([])
  pruned.aliases |> expect.to_equal([#(alias, root_id)])
}

pub fn shared_tree_change_rebase_preserves_trailing_sequence_tombstone_test() {
  let assert Ok(authored_sequence) =
    sequence_field.from_marks([
      sequence_field.Mark(
        1,
        Some(atom(0)),
        sequence_field.Attach(sequence_field.Insert(atom(0))),
        None,
      ),
      sequence_field.Mark(1, Some(atom(10)), sequence_field.Noop, None),
    ])
  let assert Ok(empty_sequence) = sequence_field.from_marks([])
  let assert Ok(authored) =
    checked(
      change.ChangeData(
        ..empty_data(),
        max_local_id: 10,
        revisions: [change.RevisionInfo(revision_a(), None)],
        fields: [#("root", change.SequenceField(authored_sequence))],
      ),
    )
  let assert Ok(base) =
    checked(
      change.ChangeData(
        ..empty_data(),
        revisions: [change.RevisionInfo(revision_b(), None)],
        fields: [#("root", change.SequenceField(empty_sequence))],
      ),
    )
  let assert Ok(context) =
    change.rebase_context([
      change.RevisionInfo(revision_a(), None),
      change.RevisionInfo(revision_b(), None),
    ])
  let assert Ok(rebased) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, authored),
      change.TaggedChange(Some(revision_b()), None, base),
      context,
    )
  let assert [#("root", change.SequenceField(rebased_sequence))] =
    change.to_data(rebased).fields
  sequence_field.to_marks(rebased_sequence)
  |> expect.to_equal([
    sequence_field.Mark(
      1,
      Some(atom(0)),
      sequence_field.Attach(sequence_field.Insert(atom(0))),
      None,
    ),
    sequence_field.Mark(1, Some(atom(10)), sequence_field.Noop, None),
  ])
}

pub fn shared_tree_change_removed_roots_and_refreshers_follow_ranges_test() {
  let child = atom(5)
  let field =
    change.ValueField(optional_field.FieldChange(
      [#(atom(10), atom(11))],
      [
        #(optional_field.Detached(atom(20)), child),
        #(optional_field.Active, atom(6)),
      ],
      Some(optional_field.Replacement(
        False,
        Some(optional_field.Detached(atom(30))),
        atom(31),
      )),
    ))
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 31,
      fields: [#("root", field)],
      nodes: [
        #(child, node_change([])),
        #(atom(6), node_change([])),
      ],
      parents: [
        #(child, change.ParentField(None, "root")),
        #(atom(6), change.ParentField(None, "root")),
      ],
      builds: [
        forest.Build(atom(19), [
          NumberValue(19.0),
          NumberValue(20.0),
        ]),
      ],
      refreshers: [forest.Build(atom(99), [NumberValue(99.0)])],
    )
  let assert Ok(authored) = checked(data)
  let assert Ok(roots) = change.relevant_removed_roots(authored)
  roots |> expect.to_equal([atom(10), atom(20), atom(30)])

  let assert Ok(refreshed) =
    change.update_refreshers(authored, roots, [
      forest.Build(atom(10), [NumberValue(10.0)]),
      forest.Build(atom(29), [
        NumberValue(29.0),
        NumberValue(30.0),
      ]),
    ])
  change.to_data(refreshed).refreshers
  |> expect.to_equal([
    forest.Build(atom(10), [NumberValue(10.0)]),
    forest.Build(atom(30), [NumberValue(30.0)]),
  ])

  let assert Error(CorruptData(_, _)) =
    change.update_refreshers(authored, [atom(40)], [])
  Nil
}

pub fn shared_tree_change_compose_cancels_matching_build_destroy_test() {
  let build = forest.Build(atom(10), [NumberValue(1.0)])
  let assert Ok(first) =
    checked(change.ChangeData(..empty_data(), builds: [build]))
  let assert Ok(second) =
    checked(
      change.ChangeData(..empty_data(), destroys: [forest.Destroy(atom(10), 1)]),
    )
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(None, None, first),
      change.TaggedChange(None, None, second),
    ])
  change.to_data(composed).builds |> expect.to_equal([])
  change.to_data(composed).destroys |> expect.to_equal([])

  let assert Ok(mismatch) =
    checked(
      change.ChangeData(..empty_data(), destroys: [forest.Destroy(atom(10), 2)]),
    )
  let assert Error(CorruptData(_, _)) =
    change.compose([
      change.TaggedChange(None, None, first),
      change.TaggedChange(None, None, mismatch),
    ])
  Nil
}

pub fn shared_tree_change_compose_normalizes_generic_concrete_fields_test() {
  let first_id = atom(1)
  let second_id = atom_b(1)
  let assert Ok(first) =
    checked(
      change.ChangeData(
        ..empty_data(),
        fields: [#("root", change.GenericField([#(0, first_id)]))],
        nodes: [#(first_id, node_change([]))],
        parents: [#(first_id, change.ParentField(None, "root"))],
      ),
    )
  let assert Ok(second) =
    checked(
      change.ChangeData(
        ..empty_data(),
        fields: [
          #(
            "root",
            change.ValueField(optional_field.FieldChange(
              [],
              [#(optional_field.Active, second_id)],
              None,
            )),
          ),
        ],
        nodes: [#(second_id, node_change([]))],
        parents: [#(second_id, change.ParentField(None, "root"))],
      ),
    )
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
    ])
  let data = change.to_data(composed)
  data.fields
  |> expect.to_equal([
    #(
      "root",
      change.ValueField(optional_field.FieldChange(
        [],
        [#(optional_field.Active, first_id)],
        None,
      )),
    ),
  ])
  data.aliases |> expect.to_equal([#(second_id, first_id)])
}

pub fn shared_tree_change_compose_keeps_earlier_duplicate_content_test() {
  let earlier = forest.Build(atom(10), [NumberValue(1.0)])
  let later = forest.Build(atom(10), [NumberValue(2.0)])
  let assert Ok(first) =
    checked(
      change.ChangeData(..empty_data(), builds: [earlier], refreshers: [earlier]),
    )
  let assert Ok(second) =
    checked(
      change.ChangeData(..empty_data(), builds: [later], refreshers: [later]),
    )
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(None, None, first),
      change.TaggedChange(None, None, second),
    ])
  change.to_data(composed).builds |> expect.to_equal([earlier])
  change.to_data(composed).refreshers |> expect.to_equal([earlier])
}

pub fn shared_tree_change_compose_collects_tagged_rollback_metadata_test() {
  let assert Ok(first) = checked(empty_data())
  let assert Ok(second) = checked(empty_data())
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_b()), Some(revision_a()), first),
      change.TaggedChange(Some(revision_c), None, second),
    ])
  change.to_data(composed).revisions
  |> expect.to_equal([
    change.RevisionInfo(revision_b(), Some(revision_a())),
    change.RevisionInfo(revision_c, None),
    change.RevisionInfo(revision_a(), None),
  ])
}

pub fn shared_tree_change_delta_omits_empty_generic_fields_test() {
  let assert Ok(authored) =
    checked(
      change.ChangeData(..empty_data(), fields: [
        #("root", change.GenericField([])),
      ]),
    )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(None, None, authored))
  forest.delta_data(delta).fields |> expect.to_equal([])
}

pub fn shared_tree_change_invert_distinguishes_rollback_and_undo_test() {
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let authored =
    authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let tagged = change.TaggedChange(Some(revision_a()), None, authored)

  let assert Ok(rollback) = change.invert(tagged, True, revision_c)
  let rollback_data = change.to_data(rollback)
  rollback_data.max_local_id |> expect.to_equal(3)
  rollback_data.revisions
  |> expect.to_equal([
    change.RevisionInfo(revision_c, Some(revision_a())),
  ])
  rollback_data.destroys
  |> expect.to_equal([forest.Destroy(atom(0), 1)])

  let initial = initial_forest()
  let assert Ok(old_x) = forest.locate(initial, ["point", "x"])
  let assert Ok(authored_delta) = change.into_delta(tagged)
  let assert Ok(changed) = forest.apply_delta(initial, authored_delta)
  let assert Ok(rollback_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_c),
      Some(revision_a()),
      rollback,
    ))
  let assert Ok(restored) = forest.apply_delta(changed, rollback_delta)
  forest.visible_root(restored) |> expect.to_equal(Ok(Some(root())))
  forest.locate(restored, ["point", "x"]) |> expect.to_equal(Ok(old_x))

  let assert Ok(undo) = change.invert(tagged, False, revision_c)
  let undo_data = change.to_data(undo)
  undo_data.max_local_id |> expect.to_equal(4)
  undo_data.revisions
  |> expect.to_equal([change.RevisionInfo(revision_c, None)])
  undo_data.destroys |> expect.to_equal([])
}

pub fn shared_tree_change_invert_reserves_each_original_revision_test() {
  let first = authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let second =
    authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
    ])
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Ok(undo) =
    change.invert(change.TaggedChange(None, None, composed), False, revision_c)
  let data = change.to_data(undo)
  data.max_local_id |> expect.to_equal(9)
  let assert [
    #(
      _,
      change.NodeChange(
        fields: [#("x", change.ValueField(x)), #("y", change.ValueField(y))],
        ..,
      ),
    ),
    _,
  ] = data.nodes
  let assert optional_field.FieldChange(_, _, Some(x)) = x
  let assert optional_field.FieldChange(_, _, Some(y)) = y
  x.detach_id |> expect.to_equal(AtomId(Some(revision_c), 8))
  y.detach_id |> expect.to_equal(AtomId(Some(revision_c), 9))

  let assert Ok(rollback) =
    change.invert(change.TaggedChange(None, None, composed), True, revision_c)
  let rollback = change.to_data(rollback)
  rollback.max_local_id |> expect.to_equal(7)
  rollback.destroys
  |> expect.to_equal([
    forest.Destroy(atom(0), 1),
    forest.Destroy(atom_b(0), 1),
  ])
}

pub fn shared_tree_change_invert_rejects_destroying_change_test() {
  let data =
    change.ChangeData(..empty_data(), destroys: [forest.Destroy(atom(10), 1)])
  let assert Ok(authored) = checked(data)
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Error(CorruptData(_, _)) =
    change.invert(
      change.TaggedChange(Some(revision_a()), None, authored),
      True,
      revision_c,
    )
  Nil
}

pub fn shared_tree_change_invert_allocator_exhaustion_is_atomic_test() {
  let field =
    change.OptionalField(optional_field.FieldChange(
      [],
      [],
      Some(optional_field.Replacement(
        False,
        Some(optional_field.Active),
        atom(0),
      )),
    ))
  let data =
    change.ChangeData(
      ..empty_data(),
      max_local_id: 9_007_199_254_740_991,
      revisions: [change.RevisionInfo(revision_a(), None)],
      fields: [#("root", field)],
    )
  let assert Ok(authored) = checked(data)
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let assert Error(CorruptData(_, _)) =
    change.invert(
      change.TaggedChange(Some(revision_a()), None, authored),
      False,
      revision_c,
    )
  change.to_data(authored) |> expect.to_equal(data)
}

pub fn shared_tree_change_invert_synthetic_reserves_metadata_revisions_test() {
  let assert Ok(first) = checked(synthetic_first_data())
  let assert Ok(inverse) =
    change.invert(
      change.TaggedChange(Some(revision_a()), None, first),
      False,
      revision_b(),
    )
  change.to_data(inverse)
  |> expect.to_equal(
    change.ChangeData(
      ..empty_data(),
      max_local_id: 43,
      revisions: [change.RevisionInfo(revision_b(), None)],
      fields: [
        #(
          "root",
          change.OptionalField(optional_field.FieldChange(
            [],
            [#(optional_field.Active, atom_b(4))],
            Some(optional_field.Replacement(False, None, atom_b(42))),
          )),
        ),
      ],
      nodes: [
        #(
          atom(4),
          node_change([
            #(
              "nested-required",
              change.ValueField(optional_field.set(False, atom(41), atom_b(43))),
            ),
            #(
              "pruned-optional",
              change.OptionalField(optional_field.FieldChange(
                [],
                [#(optional_field.Active, atom(5))],
                None,
              )),
            ),
          ]),
        ),
        #(atom(5), node_change([])),
      ],
      parents: [
        #(atom(4), change.ParentField(None, "root")),
        #(atom(5), change.ParentField(Some(atom(4)), "pruned-optional")),
      ],
      aliases: [#(atom_b(4), atom(4))],
    ),
  )
}

pub fn shared_tree_change_invert_restores_clear_and_parent_replacement_test() {
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let initial = initial_forest()
  let assert Ok(set) =
    edit(
      stored_schema(),
      initial,
      revision_a(),
      SetField(["note"], StringValue("present")),
    )
  let assert Ok(set_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, set))
  let assert Ok(with_note) = forest.apply_delta(initial, set_delta)
  let assert Ok(old_note) = forest.locate(with_note, ["note"])
  let assert Ok(clear) =
    edit(stored_schema(), with_note, revision_b(), ClearField(["note"]))
  let assert Ok(clear_delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, clear))
  let assert Ok(without_note) = forest.apply_delta(with_note, clear_delta)
  let assert Ok(clear_rollback) =
    change.invert(
      change.TaggedChange(Some(revision_b()), None, clear),
      True,
      revision_c,
    )
  let assert Ok(clear_rollback_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_c),
      Some(revision_b()),
      clear_rollback,
    ))
  let assert Ok(restored_note) =
    forest.apply_delta(without_note, clear_rollback_delta)
  forest.locate(restored_note, ["note"])
  |> expect.to_equal(Ok(old_note))
  forest.read_node(restored_note, old_note)
  |> expect.to_equal(Ok(StringValue("present")))

  let assert Ok(old_point) = forest.locate(initial, ["point"])
  let parent = authored(revision_a(), SetField(["point"], point(10.0, 20.0)))
  let assert Ok(parent_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, parent))
  let assert Ok(replaced) = forest.apply_delta(initial, parent_delta)
  let assert Ok(parent_rollback) =
    change.invert(
      change.TaggedChange(Some(revision_a()), None, parent),
      True,
      revision_c,
    )
  let assert Ok(parent_rollback_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_c),
      Some(revision_a()),
      parent_rollback,
    ))
  let assert Ok(restored_parent) =
    forest.apply_delta(replaced, parent_rollback_delta)
  forest.locate(restored_parent, ["point"])
  |> expect.to_equal(Ok(old_point))
  forest.read_node(restored_parent, old_point)
  |> expect.to_equal(Ok(point(1.0, 2.0)))
}

pub fn shared_tree_change_rebase_independent_nested_fields_test() {
  let first = authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let second =
    authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let assert Ok(context) =
    change.rebase_context([
      change.RevisionInfo(revision_a(), None),
      change.RevisionInfo(revision_b(), None),
    ])
  let assert Ok(rebased) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
      context,
    )
  let initial = initial_forest()
  let assert Ok(second_delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, second))
  let assert Ok(after_second) = forest.apply_delta(initial, second_delta)
  let assert Ok(rebased_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, rebased))
  let assert Ok(updated) = forest.apply_delta(after_second, rebased_delta)
  forest.visible_root(updated)
  |> expect.to_equal(
    Ok(
      Some(
        ObjectValue("Root", [
          #("point", point(7.0, 9.0)),
        ]),
      ),
    ),
  )
}

pub fn shared_tree_change_rebase_parent_child_keeps_old_object_test() {
  let child =
    authored(revision_a(), SetField(["point", "x"], NumberValue(42.0)))
  let parent = authored(revision_b(), SetField(["point"], point(10.0, 20.0)))
  let assert Ok(context) =
    change.rebase_context([
      change.RevisionInfo(revision_a(), None),
      change.RevisionInfo(revision_b(), None),
    ])
  let assert Ok(child_over_parent) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, child),
      change.TaggedChange(Some(revision_b()), None, parent),
      context,
    )
  let rebased_data = change.to_data(child_over_parent)
  let assert [
    #(_, _),
    #(
      root_node_id,
      change.NodeChange(
        fields: [#("point", change.ValueField(point_change))],
        ..,
      ),
    ),
  ] = rebased_data.nodes
  root_node_id |> expect.to_equal(atom(3))
  let assert optional_field.FieldChange(
    [],
    [#(optional_field.Detached(detached), child_id)],
    None,
  ) = point_change
  detached |> expect.to_equal(atom_b(1))
  child_id |> expect.to_equal(atom(2))
  let initial = initial_forest()
  let assert Ok(old_point) = forest.locate(initial, ["point"])
  let assert Ok(parent_delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, parent))
  let assert Ok(replaced) = forest.apply_delta(initial, parent_delta)
  let assert Ok(child_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_a()),
      None,
      child_over_parent,
    ))
  let assert Ok(updated) = forest.apply_delta(replaced, child_delta)
  forest.read(updated, ["point"])
  |> expect.to_equal(Ok(Some(point(10.0, 20.0))))
  forest.read_node(updated, old_point)
  |> expect.to_equal(Ok(point(42.0, 2.0)))

  let assert Ok(parent_over_child) =
    change.rebase(
      change.TaggedChange(Some(revision_b()), None, parent),
      change.TaggedChange(Some(revision_a()), None, child),
      context,
    )
  let parent_data = change.to_data(parent)
  change.to_data(parent_over_child)
  |> expect.to_equal(change.ChangeData(..parent_data, max_local_id: 3))
  let assert Ok(child_authored_delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, child))
  let assert Ok(child_first) = forest.apply_delta(initial, child_authored_delta)
  let assert Ok(parent_rebased_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_b()),
      None,
      parent_over_child,
    ))
  let assert Ok(opposite) =
    forest.apply_delta(child_first, parent_rebased_delta)
  forest.read(opposite, ["point"])
  |> expect.to_equal(Ok(Some(point(10.0, 20.0))))
  forest.read_node(opposite, old_point)
  |> expect.to_equal(Ok(point(42.0, 2.0)))
}

pub fn shared_tree_change_rebase_repeated_replacement_keeps_detached_target_test() {
  let revision_c = revision("00000000-0000-4000-8000-0000000000c0")
  let child =
    authored(revision_a(), SetField(["point", "x"], NumberValue(42.0)))
  let first_parent =
    authored(revision_b(), SetField(["point"], point(10.0, 20.0)))
  let assert Ok(context) =
    change.rebase_context([
      change.RevisionInfo(revision_a(), None),
      change.RevisionInfo(revision_b(), None),
      change.RevisionInfo(revision_c, None),
    ])
  let assert Ok(detached_child) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, child),
      change.TaggedChange(Some(revision_b()), None, first_parent),
      context,
    )

  let initial = initial_forest()
  let assert Ok(original_point) = forest.locate(initial, ["point"])
  let assert Ok(first_parent_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_b()),
      None,
      first_parent,
    ))
  let assert Ok(after_first_parent) =
    forest.apply_delta(initial, first_parent_delta)
  let assert Ok(intermediate_point) =
    forest.locate(after_first_parent, ["point"])
  let assert Ok(second_parent) =
    edit(
      stored_schema(),
      after_first_parent,
      revision_c,
      SetField(["point"], point(100.0, 200.0)),
    )
  let assert Ok(rebased_again) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, detached_child),
      change.TaggedChange(Some(revision_c), None, second_parent),
      context,
    )
  change.to_data(rebased_again)
  |> expect.to_equal(change.to_data(detached_child))
  let assert Ok(second_parent_delta) =
    change.into_delta(change.TaggedChange(Some(revision_c), None, second_parent))
  let assert Ok(after_second_parent) =
    forest.apply_delta(after_first_parent, second_parent_delta)
  let assert Ok(rebased_delta) =
    change.into_delta(change.TaggedChange(
      Some(revision_a()),
      None,
      rebased_again,
    ))
  let assert Ok(updated) =
    forest.apply_delta(after_second_parent, rebased_delta)
  forest.read(updated, ["point"])
  |> expect.to_equal(Ok(Some(point(100.0, 200.0))))
  forest.read_node(updated, intermediate_point)
  |> expect.to_equal(Ok(point(10.0, 20.0)))
  forest.read_node(updated, original_point)
  |> expect.to_equal(Ok(point(42.0, 2.0)))
}

pub fn shared_tree_change_rebase_requires_complete_context_test() {
  let first = authored(revision_a(), SetField(["point", "x"], NumberValue(7.0)))
  let second =
    authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let assert Ok(context) =
    change.rebase_context([change.RevisionInfo(revision_a(), None)])
  let assert Error(InvalidHistory(_)) =
    change.rebase(
      change.TaggedChange(Some(revision_a()), None, first),
      change.TaggedChange(Some(revision_b()), None, second),
      context,
    )
  Nil
}

pub fn shared_tree_change_optional_root_leaf_values_match_upstream_test() {
  let string_schema =
    "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}"
  let null_schema =
    "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.null\":{\"kind\":{\"leaf\":4}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.null\"]}}"
  let view = revision("00000000-0000-4000-8000-000000000002")

  [#(string_schema, StringValue("after")), #(null_schema, NullValue)]
  |> list.each(fn(example) {
    let assert Ok(stored) = schema.stored_from_string(example.0)
    let assert Ok(initial) = forest.new(view, stored, None)
    let assert Ok(authored) =
      edit(stored, initial, revision_a(), SetField([], example.1))
    change.to_data(authored)
    |> expect.to_equal(
      change.ChangeData(
        ..empty_data(),
        max_local_id: 1,
        revisions: [change.RevisionInfo(revision_a(), None)],
        fields: [
          #(
            "rootFieldKey",
            change.OptionalField(optional_field.set(True, atom(1), atom(0))),
          ),
        ],
        builds: [forest.Build(atom(1), [example.1])],
      ),
    )
    let assert Ok(delta) =
      change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
    let assert Ok(updated) = forest.apply_delta(initial, delta)
    forest.visible_root(updated) |> expect.to_equal(Ok(Some(example.1)))
  })
}

pub fn shared_tree_change_optional_root_clear_retains_old_leaf_test() {
  let string_schema =
    "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}"
  let assert Ok(stored) = schema.stored_from_string(string_schema)
  let view = revision("00000000-0000-4000-8000-000000000002")
  let assert Ok(initial) = forest.new(view, stored, Some(StringValue("before")))
  let assert Ok(old_root) = forest.locate(initial, [])
  let assert Ok(authored) = edit(stored, initial, revision_b(), ClearField([]))
  change.to_data(authored)
  |> expect.to_equal(
    change.ChangeData(
      ..empty_data(),
      max_local_id: 0,
      revisions: [change.RevisionInfo(revision_b(), None)],
      fields: [
        #(
          "rootFieldKey",
          change.OptionalField(optional_field.clear(False, atom_b(0))),
        ),
      ],
    ),
  )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_b()), None, authored))
  let assert Ok(updated) = forest.apply_delta(initial, delta)
  forest.visible_root(updated) |> expect.to_equal(Ok(None))
  forest.locate_detached(updated, atom_b(0))
  |> expect.to_equal(Ok(old_root))
  forest.read_node(updated, old_root)
  |> expect.to_equal(Ok(StringValue("before")))
}

pub fn shared_tree_change_optional_clear_present_keeps_parent_attached_test() {
  let initial_value =
    ObjectValue("Root", [
      #("point", point(1.0, 2.0)),
      #("note", StringValue("present")),
    ])
  let view = revision("00000000-0000-4000-8000-000000000002")
  let assert Ok(initial) =
    forest.new(view, stored_schema(), Some(initial_value))
  let assert Ok(old_point) = forest.locate(initial, ["point"])
  let assert Ok(old_note) = forest.locate(initial, ["note"])
  let assert Ok(authored) =
    edit(stored_schema(), initial, revision_a(), ClearField(["note"]))
  change.to_data(authored)
  |> expect.to_equal(
    change.ChangeData(
      ..empty_data(),
      max_local_id: 1,
      revisions: [change.RevisionInfo(revision_a(), None)],
      fields: [
        #("rootFieldKey", change.GenericField([#(0, atom(1))])),
      ],
      nodes: [
        #(
          atom(1),
          node_change([
            #(
              "note",
              change.OptionalField(optional_field.clear(False, atom(0))),
            ),
          ]),
        ),
      ],
      parents: [
        #(atom(1), change.ParentField(None, "rootFieldKey")),
      ],
    ),
  )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(Some(revision_a()), None, authored))
  let assert Ok(updated) = forest.apply_delta(initial, delta)
  forest.read(updated, ["note"]) |> expect.to_equal(Ok(None))
  forest.is_attached(updated, old_point) |> expect.to_equal(Ok(True))
  forest.locate_detached(updated, atom(0))
  |> expect.to_equal(Ok(old_note))
}

pub fn shared_tree_change_compose_reversed_nested_edits_matches_upstream_test() {
  let x = authored(revision_a(), SetField(["point", "x"], NumberValue(42.0)))
  let y = authored(revision_b(), SetField(["point", "y"], NumberValue(9.0)))
  let assert Ok(composed) =
    change.compose([
      change.TaggedChange(Some(revision_b()), None, y),
      change.TaggedChange(Some(revision_a()), None, x),
    ])
  change.to_data(composed)
  |> expect.to_equal(
    change.ChangeData(
      ..empty_data(),
      max_local_id: 3,
      revisions: [
        change.RevisionInfo(revision_b(), None),
        change.RevisionInfo(revision_a(), None),
      ],
      fields: [
        #("rootFieldKey", change.GenericField([#(0, atom_b(3))])),
      ],
      nodes: [
        #(
          atom_b(2),
          node_change([
            #(
              "y",
              change.ValueField(optional_field.set(False, atom_b(0), atom_b(1))),
            ),
            #(
              "x",
              change.ValueField(optional_field.set(False, atom(0), atom(1))),
            ),
          ]),
        ),
        #(
          atom_b(3),
          node_change([
            #("point", change.GenericField([#(0, atom_b(2))])),
          ]),
        ),
      ],
      parents: [
        #(atom_b(2), change.ParentField(Some(atom_b(3)), "point")),
        #(atom_b(3), change.ParentField(None, "rootFieldKey")),
      ],
      aliases: [#(atom(2), atom_b(2)), #(atom(3), atom_b(3))],
      builds: [
        forest.Build(atom(0), [NumberValue(42.0)]),
        forest.Build(atom_b(0), [NumberValue(9.0)]),
      ],
    ),
  )
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(None, None, composed))
  let assert Ok(updated) = forest.apply_delta(initial_forest(), delta)
  forest.read(updated, ["point"])
  |> expect.to_equal(Ok(Some(point(42.0, 9.0))))
}

pub fn shared_tree_change_delta_represents_additive_nested_fields_test() {
  let first = synthetic_first_data()
  let root =
    change.OptionalField(optional_field.FieldChange(
      [#(atom(30), atom_b(51))],
      [#(optional_field.Active, atom_b(4))],
      Some(optional_field.Replacement(
        True,
        Some(optional_field.Detached(atom_b(50))),
        atom(31),
      )),
    ))
  let data =
    change.ChangeData(
      ..first,
      max_local_id: 51,
      revisions: [
        change.RevisionInfo(revision_a(), None),
        change.RevisionInfo(revision_b(), None),
      ],
      fields: [#("root", root)],
    )
  let assert Ok(authored) = checked(data)
  let assert Ok(delta) =
    change.into_delta(change.TaggedChange(None, None, authored))
  forest.delta_data(delta)
  |> expect.to_equal(
    forest.DeltaData(
      latest_revision: None,
      fields: [
        #(
          "root",
          forest.FieldDelta([
            forest.Mark(1, Some(atom_b(50)), None, [
              #(
                "nested-required",
                forest.FieldDelta([
                  forest.Mark(1, Some(atom(40)), Some(atom(41)), []),
                ]),
              ),
              #(
                "pruned-optional",
                forest.FieldDelta([forest.Mark(1, None, None, [])]),
              ),
            ]),
          ]),
        ),
      ],
      build: [forest.Build(atom(20), [StringValue("built")])],
      refreshers: [forest.Build(atom_b(21), [StringValue("stale")])],
      global: [],
      rename: [forest.Rename(atom(30), atom_b(51), 1)],
      destroy: [],
    ),
  )
}

pub fn shared_tree_change_additive_nested_delta_application_is_atomic_test() {
  let initial = initial_forest()
  let assert Ok(before) = forest.export_data(initial)
  let assert Ok(delta) =
    forest.delta(
      forest.DeltaData(
        latest_revision: Some(revision_a()),
        fields: [
          #(
            "rootFieldKey",
            forest.FieldDelta([
              forest.Mark(1, Some(atom(30)), None, [
                #("point", forest.FieldDelta([])),
              ]),
            ]),
          ),
        ],
        build: [],
        refreshers: [],
        global: [],
        rename: [],
        destroy: [],
      ),
    )
  forest.apply_delta(initial, delta)
  |> expect.to_equal(
    Error(CorruptData(
      "rootFieldKey",
      "attach-only mark cannot change an old child",
    )),
  )
  forest.export_data(initial) |> expect.to_equal(Ok(before))
}
