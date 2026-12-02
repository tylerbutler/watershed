import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect
import watershed/fluid_ids
import watershed/json_ot
import watershed/tree/change
import watershed/tree/codec
import watershed/tree/fixtures
import watershed/tree/forest
import watershed/tree/optional_field
import watershed/tree/schema
import watershed/tree/shared_change
import watershed/tree/types
import watershed/wire

const session_a = "10000000-0000-4000-8000-000000000001"

fn session(raw: String) -> fluid_ids.SessionId {
  let assert Ok(session) = fluid_ids.session_id(raw)
  session
}

pub fn shared_tree_codec_empty_schema_test() {
  let raw =
    "{\"version\":2,\"nodes\":{},\"root\":{\"kind\":\"Forbidden\",\"types\":[]}}"
  let assert Ok(schema.EmptySchema) = codec.decode_schema(raw)
  let assert Ok(encoded) = codec.encode_schema(schema.EmptySchema)
  codec.decode_schema(json.to_string(encoded))
  |> expect.to_equal(Ok(schema.EmptySchema))
}

pub fn shared_tree_codec_rejects_noncanonical_empty_schema_test() {
  let assert Error(_) =
    codec.decode_schema(
      "{\"version\":2,\"nodes\":{},\"root\":{\"kind\":\"Forbidden\",\"types\":[]},\"metadata\":{}}",
    )
  Nil
}

pub fn shared_tree_codec_revision_uses_compressor_space_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(stable) = fluid_ids.decompress(compressor, local)
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let encode_context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let assert Ok(encoded) =
    codec.encode_stable_revision(stable, encode_context, "revision")
  encoded |> expect.to_equal(0)
  codec.decode_stable_revision(encoded, owner, decode_context, "revision")
  |> expect.to_equal(Ok(stable))
}

pub fn shared_tree_codec_revision_requires_known_context_test() {
  let owner = session(session_a)
  let compressor = fluid_ids.new(owner)
  let assert Ok(stable) = fluid_ids.stable_id(session_a)
  let assert Error(_) =
    codec.encode_stable_revision(
      stable,
      codec.EncodeContext(codec.Fluid310, compressor, None),
      "revision",
    )
  let assert Error(_) =
    codec.decode_stable_revision(
      -1,
      owner,
      codec.DecodeContext(codec.Fluid310, compressor),
      "revision",
    )
  Nil
}

pub fn shared_tree_codec_decodes_raw_v7_generic_message_test() {
  let fixture_result = fixtures.load("tree-codecs")
  fixture_result |> expect.to_be_ok
  let assert Ok(fixture) = fixture_result
  let fixtures.Case(input:, ..) = fixture
  let allocation_decoder =
    decode.at(["contents", "contents"], decode.dynamic)
    |> decode.map(wire.dynamic_to_json)
  let metadata_decoder = {
    use raw <- decode.field("raw", decode.string)
    use session <- decode.field("session", decode.string)
    use compressor <- decode.field("compressor", decode.string)
    use allocations <- decode.field(
      "allocationMessages",
      decode.list(allocation_decoder),
    )
    decode.success(#(raw, session, compressor, allocations))
  }
  let parsed =
    json.parse(
      json.to_string(input),
      decode.at(["metadataMessage"], metadata_decoder),
    )
  parsed |> expect.to_be_ok
  let assert Ok(#(raw, local_session, serialized, allocations)) = parsed
  let session_result = fluid_ids.session_id(local_session)
  session_result |> expect.to_be_ok
  let assert Ok(local_session) = session_result
  let compressor_result =
    fluid_ids.deserialize(json.string(serialized), local_session)
  compressor_result |> expect.to_be_ok
  let assert Ok(compressor) = compressor_result
  let finalized =
    list.try_fold(allocations, compressor, fn(compressor, encoded) {
      let assert Ok(range) = fluid_ids.creation_range_from_json(encoded)
      case range.session_id == local_session {
        True -> Ok(compressor)
        False -> fluid_ids.finalize(compressor, range)
      }
    })
  finalized |> expect.to_be_ok
  let assert Ok(compressor) = finalized
  let assert Ok(before) = fluid_ids.serialize(compressor, True)
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let decoded = codec.decode_message(raw, context)
  decoded |> expect.to_be_ok
  let assert Ok(message) = decoded
  let codec.TreeMessage(
    codec.WireCommit(revision, originator, changes, metadata),
    extras,
  ) = message
  fluid_ids.session_id_to_string(originator)
  |> expect.to_equal("a0693eac-892a-4396-86f7-ad20dc1cade2")
  fluid_ids.stable_id_to_string(revision)
  |> expect.to_equal("a0693eac-892a-4396-86f7-ad20dc1cade2")
  let assert [shared_change.DataChange(data_change)] = changes
  let data = change.to_data(data_change)
  data.max_local_id |> expect.to_equal(2)
  let assert [#("rootFieldKey", change.GenericField([#(0, child_id)]))] =
    data.fields
  child_id.local_id |> expect.to_equal(3)
  let assert [
    #(
      _,
      change.NodeChange(
        fields: [#("title", change.ValueField(title_change))],
        ..,
      ),
    ),
  ] = data.nodes
  let assert Some(replacement) = title_change.replacement
  replacement.was_empty |> expect.to_be_false
  let assert Some(optional_field.Detached(source)) = replacement.source
  source.local_id |> expect.to_equal(0)
  replacement.detach_id.local_id |> expect.to_equal(1)
  let assert [build] = data.builds
  build.id.local_id |> expect.to_equal(0)
  build.trees |> expect.to_equal([types.StringValue("right")])
  let assert Some(codec.CustomMetadata(Some(value), children)) = metadata
  json.to_string(value)
  |> string.contains("\"source\":\"watershed\"")
  |> expect.to_be_true
  list.length(children) |> expect.to_equal(2)
  let assert [#("toleratedEnvelopeProperty", extra)] = extras
  json.to_string(extra) |> expect.to_equal("{\"preserved\":true}")
  let assert Ok(encoded) =
    codec.encode_message(
      message,
      codec.EncodeContext(codec.Fluid310, compressor, None),
    )
  codec.decode_message(json.to_string(encoded), context)
  |> expect.to_equal(Ok(message))
  fluid_ids.serialize(compressor, True) |> expect.to_equal(Ok(before))
}

pub fn shared_tree_codec_decodes_identifier_builds_and_refreshers_test() {
  let assert Ok(fixtures.Case(input: input, ..)) =
    fixtures.load("transaction-wire")
  let assert Ok(nonviolated_raw) =
    json.parse(
      json.to_string(input),
      decode.at(["messageBytes", "nonviolated"], decode.string),
    )
  let assert Ok(violated_raw) =
    json.parse(
      json.to_string(input),
      decode.at(["messageBytes", "violated"], decode.string),
    )
  let assert Ok(nonviolated_compressor_raw) =
    json.parse(
      json.to_string(input),
      decode.at(["compressor", "nonviolated", "serialized"], decode.string),
    )
  let assert Ok(nonviolated_session_raw) =
    json.parse(
      json.to_string(input),
      decode.at(["compressor", "nonviolated", "sessionId"], decode.string),
    )
  let assert Ok(violated_compressor_raw) =
    json.parse(
      json.to_string(input),
      decode.at(["compressor", "violated", "serialized"], decode.string),
    )
  let assert Ok(violated_session_raw) =
    json.parse(
      json.to_string(input),
      decode.at(["compressor", "violated", "sessionId"], decode.string),
    )
  let nonviolated_session_result = fluid_ids.session_id(nonviolated_session_raw)
  nonviolated_session_result |> expect.to_be_ok()
  let assert Ok(nonviolated_session) = nonviolated_session_result
  let nonviolated_compressor_result =
    fluid_ids.deserialize(
      json.string(nonviolated_compressor_raw),
      nonviolated_session,
    )
  nonviolated_compressor_result |> expect.to_be_ok()
  let assert Ok(nonviolated_compressor) = nonviolated_compressor_result
  let violated_session_result = fluid_ids.session_id(violated_session_raw)
  violated_session_result |> expect.to_be_ok()
  let assert Ok(violated_session) = violated_session_result
  let violated_compressor_result =
    fluid_ids.deserialize(
      json.string(violated_compressor_raw),
      violated_session,
    )
  violated_compressor_result |> expect.to_be_ok()
  let assert Ok(violated_compressor) = violated_compressor_result
  let stored = transaction_identifier_schema()

  let nonviolated_decoded =
    codec.decode_message_with_schema(
      nonviolated_raw,
      codec.DecodeContext(codec.Fluid310, nonviolated_compressor),
      stored,
    )
  nonviolated_decoded |> expect.to_be_ok()
  let assert Ok(codec.TreeMessage(nonviolated_commit, _)) = nonviolated_decoded
  let codec.WireCommit(
    revision: nonviolated_revision,
    originator: nonviolated_originator,
    changes: nonviolated_changes,
    ..,
  ) = nonviolated_commit
  nonviolated_changes |> list.length |> expect.to_equal(1)
  let assert Ok(shared_change.DataChange(nonviolated)) =
    list.first(nonviolated_changes)
  fluid_ids.stable_id_to_string(nonviolated_revision)
  |> expect.to_equal("8f95be09-8376-4ff7-8755-ccd7e8124b0a")
  fluid_ids.session_id_to_string(nonviolated_originator)
  |> expect.to_equal("8f95be09-8376-4ff7-8755-ccd7e8124b06")
  let nonviolated = change.to_data(nonviolated)
  nonviolated.builds |> list.length |> expect.to_equal(2)
  let assert Ok(forest.Build(_, [types.StringValue("wire")])) =
    list.find(nonviolated.builds, fn(build) { build.id.local_id == 6 })
  let assert Ok(forest.Build(
    _,
    [
      types.ObjectValue(
        "org.watershed.shared-tree.transactions.Point",
        created_fields,
      ),
    ],
  )) = list.find(nonviolated.builds, fn(build) { build.id.local_id == 11 })
  list.key_find(created_fields, "id")
  |> expect.to_equal(
    Ok(types.StringValue("8f95be09-8376-4ff7-8755-ccd7e8124b0b")),
  )
  list.key_find(created_fields, "label")
  |> expect.to_equal(Ok(types.StringValue("wire-created")))
  list.key_find(created_fields, "x")
  |> expect.to_equal(Ok(types.NumberValue(10.0)))
  nonviolated.refreshers |> expect.to_equal([])
  nonviolated.constraint_violation_count |> expect.to_equal(0)

  let violated_decoded =
    codec.decode_message_with_schema(
      violated_raw,
      codec.DecodeContext(codec.Fluid310, violated_compressor),
      stored,
    )
  violated_decoded |> expect.to_be_ok()
  let assert Ok(codec.TreeMessage(violated_commit, _)) = violated_decoded
  let codec.WireCommit(
    revision: violated_revision,
    originator: violated_originator,
    changes: violated_changes,
    ..,
  ) = violated_commit
  violated_changes |> list.length |> expect.to_equal(1)
  let assert Ok(shared_change.DataChange(violated)) =
    list.first(violated_changes)
  fluid_ids.stable_id_to_string(violated_revision)
  |> expect.to_equal("8f95be09-8376-4ff7-8755-ccd7e8124b0a")
  fluid_ids.session_id_to_string(violated_originator)
  |> expect.to_equal("8f95be09-8376-4ff7-8755-ccd7e8124b06")
  let violated = change.to_data(violated)
  violated.refreshers |> list.length |> expect.to_equal(1)
  let assert Ok(forest.Build(
    _,
    [
      types.ObjectValue(
        "org.watershed.shared-tree.transactions.Point",
        refresher_fields,
      ),
    ],
  )) = list.find(violated.refreshers, fn(build) { build.id.local_id == 0 })
  list.key_find(refresher_fields, "id")
  |> expect.to_equal(
    Ok(types.StringValue("8f95be09-8376-4ff7-8755-ccd7e8124b08")),
  )
  list.key_find(refresher_fields, "label")
  |> expect.to_equal(Ok(types.StringValue("left-a")))
  list.key_find(refresher_fields, "x")
  |> expect.to_equal(Ok(types.NumberValue(1.0)))
  violated.constraint_violation_count |> expect.to_equal(1)
  violated.nodes
  |> list.any(fn(entry) {
    case entry.1.node_exists_constraint {
      Some(constraint) -> constraint.violated
      None -> False
    }
  })
  |> expect.to_be_true()
}

pub fn shared_tree_codec_decodes_optional_clear_test() {
  let scenario = scenario_message("optional", 2)
  scenario |> expect.to_be_ok
  let assert Ok(#(raw, local_session, serialized, allocations)) = scenario
  let assert Ok(local_session) = fluid_ids.session_id(local_session)
  let assert Ok(compressor) =
    fluid_ids.deserialize(json.string(serialized), local_session)
  let finalized =
    list.try_fold(allocations, compressor, fn(compressor, encoded) {
      let assert Ok(range) = fluid_ids.creation_range_from_json(encoded)
      case range.session_id == local_session {
        True -> Ok(compressor)
        False -> fluid_ids.finalize(compressor, range)
      }
    })
  finalized |> expect.to_be_ok
  let assert Ok(compressor) = finalized
  let decoded =
    codec.decode_message(raw, codec.DecodeContext(codec.Fluid310, compressor))
  decoded |> expect.to_be_ok
  let assert Ok(codec.TreeMessage(
    codec.WireCommit(_, _, [shared_change.DataChange(changes)], _),
    _,
  )) = decoded
  let data = change.to_data(changes)
  let assert [#("rootFieldKey", change.GenericField([#(0, root_change)]))] =
    data.fields
  let assert Ok(change.NodeChange(
    fields: [#("note", change.OptionalField(note_change))],
    ..,
  )) = list.key_find(data.nodes, root_change)
  let assert Some(replacement) = note_change.replacement
  replacement.was_empty |> expect.to_be_false
  replacement.source |> expect.to_equal(None)
  replacement.detach_id.local_id |> expect.to_equal(0)
}

fn transaction_identifier_schema() -> schema.StoredSchema {
  let parsed =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.number\":{\"kind\":{\"leaf\":0}},\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},\"org.watershed.shared-tree.transactions.Point\":{\"kind\":{\"object\":{\"id\":{\"kind\":\"Identifier\",\"types\":[\"com.fluidframework.leaf.string\"]},\"label\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.string\"]},\"x\":{\"kind\":\"Value\",\"types\":[\"com.fluidframework.leaf.number\"]}}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"org.watershed.shared-tree.transactions.Point\"]}}",
    )
  parsed |> expect.to_be_ok()
  let assert Ok(stored) = parsed
  stored
}

pub fn shared_tree_codec_preserves_bootstrap_change_order_test() {
  let assert Ok(#(raw, local_session, serialized, _)) =
    scenario_message("same-field", 0)
  let assert Ok(local_session) = fluid_ids.session_id(local_session)
  let assert Ok(compressor) =
    fluid_ids.deserialize(json.string(serialized), local_session)
  let assert Ok(codec.TreeMessage(
    codec.WireCommit(
      _,
      _,
      [
        shared_change.SchemaChange(
          schema.EmptySchema,
          schema.FixedSchema(_),
          False,
        ),
        shared_change.DataChange(_),
        shared_change.SchemaChange(
          schema.FixedSchema(_),
          schema.FixedSchema(_),
          False,
        ),
      ],
      _,
    ),
    _,
  )) =
    codec.decode_message(raw, codec.DecodeContext(codec.Fluid310, compressor))
  Nil
}

pub fn shared_tree_codec_normalizes_empty_metadata_tree_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(operation) = fluid_ids.to_op(compressor, local)
  let raw =
    "{\"revision\":"
    <> int.to_string(fluid_ids.op_id_to_int(operation))
    <> ",\"originatorId\":\""
    <> session_a
    <> "\",\"changeset\":[],\"version\":7,\"customMetadata\":{\"c\":[{}]}}"
  let assert Ok(codec.TreeMessage(codec.WireCommit(_, _, _, metadata), _)) =
    codec.decode_message(raw, codec.DecodeContext(codec.Fluid310, compressor))
  metadata |> expect.to_equal(None)
}

pub fn shared_tree_codec_encodes_native_authored_change_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let schema_raw =
    "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}"
  let assert Ok(stored) = schema.stored_from_string(schema_raw)
  let assert Ok(initial) = forest.new(revision, stored, None)
  let assert Ok(order) = codec.identity_order([revision], compressor, "change")
  let assert Ok(authored) =
    change.edit(
      stored,
      initial,
      revision,
      types.SetField([], types.StringValue("native")),
      order,
    )
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)
  let assert Ok(encoded) =
    codec.encode_modular(
      authored,
      codec.EncodeContext(codec.Fluid310, compressor, Some(stored)),
      change_context,
    )
  let assert Ok(decoded) =
    codec.decode_modular(
      encoded,
      codec.DecodeContext(codec.Fluid310, compressor),
      change_context,
    )
  change.to_data(decoded) |> expect.to_equal(change.to_data(authored))
}

pub fn shared_tree_codec_identifier_field_is_canonical_zero_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let encode_context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)
  let before_summary = fluid_ids.serialize(compressor, False)
  let before_ongoing = fluid_ids.serialize(compressor, True)
  let raw =
    "{\"changes\":[{\"fieldKey\":\"id\",\"fieldKind\":\"Identifier\",\"change\":0}]}"
  let assert Ok(encoded) = json_ot.parse_json(raw)
  let assert Ok(decoded) =
    codec.decode_modular(
      json_ot.to_json(encoded),
      decode_context,
      change_context,
    )
  change.to_data(decoded).fields
  |> expect.to_equal([#("id", change.IdentifierField)])
  let assert Ok(round_trip) =
    codec.encode_modular(decoded, encode_context, change_context)
  json.to_string(round_trip) |> expect.to_equal(raw)
  fluid_ids.serialize(compressor, False) |> expect.to_equal(before_summary)
  fluid_ids.serialize(compressor, True) |> expect.to_equal(before_ongoing)

  ["1", "-1", "null", "\"0\"", "false", "[]", "{}"]
  |> list.each(fn(payload) {
    let malformed =
      "{\"changes\":[{\"fieldKey\":\"id\",\"fieldKind\":\"Identifier\",\"change\":"
      <> payload
      <> "}]}"
    let assert Ok(value) = json_ot.parse_json(malformed)
    let assert Error(types.CorruptData(location, _)) =
      codec.decode_modular(
        json_ot.to_json(value),
        decode_context,
        change_context,
      )
    location |> expect.to_equal("modular.changes[0].change")
  })
}

pub fn shared_tree_codec_constraints_round_trip_pinned_v5_test() -> Nil {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let id = types.AtomId(Some(revision), 0)
  let assert Ok(order) = change.identity_order([#(revision, 0)])
  let assert Ok(changeset) =
    change.from_data(
      change.ChangeData(
        max_local_id: 0,
        revisions: [change.RevisionInfo(revision, None)],
        fields: [#("root", change.GenericField([#(0, id)]))],
        nodes: [
          #(
            id,
            change.NodeChange(
              fields: [],
              node_exists_constraint: Some(change.NodeExistsConstraint(True)),
              node_exists_constraint_on_revert: Some(
                change.NodeExistsConstraint(False),
              ),
            ),
          ),
        ],
        parents: [#(id, change.ParentField(None, "root"))],
        aliases: [],
        builds: [],
        destroys: [],
        refreshers: [],
        cross_field_keys: [],
        constraint_violation_count: 1,
      ),
      order,
    )
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let encode_context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let assert Ok(encoded) =
    codec.encode_modular(changeset, encode_context, change_context)
  let encoded_text = json.to_string(encoded)
  encoded_text
  |> string.contains("\"nodeExistsConstraint\":{\"violated\":true}")
  |> expect.to_be_true
  encoded_text |> string.contains("\"violations\":1") |> expect.to_be_true
  encoded_text
  |> string.contains("nodeExistsConstraintOnRevert")
  |> expect.to_be_false
  let assert Ok(decoded) =
    codec.decode_modular(encoded, decode_context, change_context)
  let decoded = change.to_data(decoded)
  decoded.constraint_violation_count |> expect.to_equal(1)
  let assert [#(_, node)] = decoded.nodes
  node.node_exists_constraint
  |> expect.to_equal(Some(change.NodeExistsConstraint(True)))
  node.node_exists_constraint_on_revert |> expect.to_equal(None)

  let malformed =
    string.replace(
      encoded_text,
      "\"violated\":true",
      "\"violated\":true,\"extra\":false",
    )
  let assert Ok(malformed) = json_ot.parse_json(malformed)
  codec.decode_modular(
    json_ot.to_json(malformed),
    decode_context,
    change_context,
  )
  |> expect.to_be_error

  let assert Ok(zero) =
    change.from_data(
      change.ChangeData(..decoded, constraint_violation_count: 0),
      order,
    )
  let assert Ok(encoded_zero) =
    codec.encode_modular(zero, encode_context, change_context)
  json.to_string(encoded_zero)
  |> string.contains("\"violations\"")
  |> expect.to_be_false
}

pub fn shared_tree_codec_rejects_malformed_violation_counts_test() -> Nil {
  let owner = session(session_a)
  let compressor = fluid_ids.new(owner)
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let change_context = codec.ChangeContext(owner, None, codec.Message)

  ["-1", "1.5", "\"1\"", "true"]
  |> list.each(fn(violations) {
    let assert Ok(value) =
      json_ot.parse_json("{\"changes\":[],\"violations\":" <> violations <> "}")
    let assert Error(types.CorruptData(location, _)) =
      codec.decode_modular(json_ot.to_json(value), context, change_context)
    location |> expect.to_equal("modular.violations")
  })
}

pub fn shared_tree_codec_rejects_malformed_node_constraints_test() -> Nil {
  let owner = session(session_a)
  let compressor = fluid_ids.new(owner)
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let change_context = codec.ChangeContext(owner, None, codec.Message)

  [
    "{}",
    "{\"violated\":\"false\"}",
    "{\"violated\":false,\"extra\":true}",
    "null",
  ]
  |> list.each(fn(constraint) {
    let raw =
      "{\"changes\":[{\"fieldKey\":\"root\",\"fieldKind\":\"ModularEditBuilder.Generic\",\"change\":[[0,{\"nodeExistsConstraint\":"
      <> constraint
      <> "}]]}]}"
    let assert Ok(value) = json_ot.parse_json(raw)
    let assert Error(types.CorruptData(location, _)) =
      codec.decode_modular(json_ot.to_json(value), context, change_context)
    location
    |> string.starts_with("modular.changes[0].change.nodeExistsConstraint")
    |> expect.to_be_true
  })

  let assert Ok(no_change) =
    json_ot.parse_json(
      "{\"changes\":[],\"noChangeConstraint\":{\"violated\":false}}",
    )
  let assert Error(types.UnsupportedFeature(location, _)) =
    codec.decode_modular(json_ot.to_json(no_change), context, change_context)
  location |> expect.to_equal("modular.noChangeConstraint")
}

pub fn shared_tree_codec_structural_constraints_round_trip_exact_json_test() -> Nil {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let encode_context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)

  [
    "{\"maxId\":0,\"changes\":[{\"fieldKey\":\"root\",\"fieldKind\":\"ModularEditBuilder.Generic\",\"change\":[[0,{\"nodeExistsConstraint\":{\"violated\":false}}]]}]}",
    "{\"maxId\":1,\"changes\":[{\"fieldKey\":\"root\",\"fieldKind\":\"ModularEditBuilder.Generic\",\"change\":[[0,{\"fieldChanges\":[{\"fieldKey\":\"child\",\"fieldKind\":\"ModularEditBuilder.Generic\",\"change\":[[0,{\"nodeExistsConstraint\":{\"violated\":false}}]]}],\"nodeExistsConstraint\":{\"violated\":false}}]]}]}",
    "{\"maxId\":1,\"changes\":[{\"fieldKey\":\"root\",\"fieldKind\":\"ModularEditBuilder.Generic\",\"change\":[[0,{\"fieldChanges\":[{\"fieldKey\":\"items\",\"fieldKind\":\"Sequence\",\"change\":[{\"count\":1,\"cellId\":1,\"changes\":{\"nodeExistsConstraint\":{\"violated\":false}}}]}]}]]}]}",
  ]
  |> list.each(fn(raw) {
    let assert Ok(value) = json_ot.parse_json(raw)
    let assert Ok(decoded) =
      codec.decode_modular(
        json_ot.to_json(value),
        decode_context,
        change_context,
      )
    let assert Ok(encoded) =
      codec.encode_modular(decoded, encode_context, change_context)
    json.to_string(encoded) |> expect.to_equal(raw)
  })
}

pub fn shared_tree_codec_alias_constraint_omits_revert_constraint_test() -> Nil {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let target = types.AtomId(Some(revision), 0)
  let alias = types.AtomId(Some(revision), 1)
  let assert Ok(order) = change.identity_order([#(revision, 0)])
  let assert Ok(changeset) =
    change.from_data(
      change.ChangeData(
        max_local_id: 1,
        revisions: [change.RevisionInfo(revision, None)],
        fields: [#("root", change.GenericField([#(0, alias)]))],
        nodes: [
          #(
            target,
            change.NodeChange(
              fields: [],
              node_exists_constraint: Some(change.NodeExistsConstraint(False)),
              node_exists_constraint_on_revert: Some(
                change.NodeExistsConstraint(True),
              ),
            ),
          ),
        ],
        parents: [#(target, change.ParentField(None, "root"))],
        aliases: [#(alias, target)],
        builds: [],
        destroys: [],
        refreshers: [],
        cross_field_keys: [],
        constraint_violation_count: 0,
      ),
      order,
    )
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)
  let assert Ok(encoded) =
    codec.encode_modular(
      changeset,
      codec.EncodeContext(codec.Fluid310, compressor, None),
      change_context,
    )
  json.to_string(encoded)
  |> expect.to_equal(
    "{\"maxId\":1,\"changes\":[{\"fieldKey\":\"root\",\"fieldKind\":\"ModularEditBuilder.Generic\",\"change\":[[0,{\"nodeExistsConstraint\":{\"violated\":false}}]]}]}",
  )
}

pub fn shared_tree_codec_violated_change_keeps_build_members_test() -> Nil {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let constrained = types.AtomId(Some(revision), 0)
  let build =
    forest.Build(types.AtomId(Some(revision), 1), [
      types.StringValue("built"),
    ])
  let refresher =
    forest.Build(types.AtomId(Some(revision), 2), [
      types.StringValue("refreshed"),
    ])
  let assert Ok(order) = change.identity_order([#(revision, 0)])
  let assert Ok(changeset) =
    change.from_data(
      change.ChangeData(
        max_local_id: 2,
        revisions: [change.RevisionInfo(revision, None)],
        fields: [#("root", change.GenericField([#(0, constrained)]))],
        nodes: [
          #(
            constrained,
            change.NodeChange(
              fields: [],
              node_exists_constraint: Some(change.NodeExistsConstraint(True)),
              node_exists_constraint_on_revert: None,
            ),
          ),
        ],
        parents: [#(constrained, change.ParentField(None, "root"))],
        aliases: [],
        builds: [build],
        destroys: [],
        refreshers: [refresher],
        cross_field_keys: [],
        constraint_violation_count: 1,
      ),
      order,
    )
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Ok(encoded) =
    codec.encode_modular(
      changeset,
      codec.EncodeContext(codec.Fluid310, compressor, None),
      change_context,
    )
  let assert Ok(json_ot.VObject(members)) =
    json_ot.parse_json(json.to_string(encoded))
  members
  |> list.map(fn(member) { member.0 })
  |> expect.to_equal([
    "builds",
    "changes",
    "maxId",
    "refreshers",
    "violations",
  ])
  let assert Ok(json_ot.VNumber(json_ot.NInt(1))) =
    list.key_find(members, "violations")
  let assert Ok(decoded) =
    codec.decode_modular(encoded, decode_context, change_context)
  let decoded = change.to_data(decoded)
  decoded.builds |> expect.to_equal([build])
  decoded.refreshers |> expect.to_equal([refresher])
  decoded.constraint_violation_count |> expect.to_equal(1)
}

pub fn shared_tree_codec_uses_ordered_schema_for_data_builds_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let assert Ok(stored) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}},\"Map\":{\"kind\":{\"map\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}}},\"root\":{\"kind\":\"Value\",\"types\":[\"Map\"]}}",
    )
  let assert Ok(order) = change.identity_order([#(revision, 0)])
  let assert Ok(data) =
    change.from_data(
      change.ChangeData(
        max_local_id: 0,
        revisions: [change.RevisionInfo(revision, None)],
        fields: [],
        nodes: [],
        parents: [],
        aliases: [],
        builds: [
          forest.Build(types.AtomId(Some(revision), 0), [
            types.MapValue("Map", []),
          ]),
        ],
        destroys: [],
        refreshers: [],
        cross_field_keys: [],
        constraint_violation_count: 0,
      ),
      order,
    )
  let schema_change =
    shared_change.SchemaChange(
      schema.EmptySchema,
      schema.FixedSchema(stored),
      False,
    )
  let context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let change_context = codec.ChangeContext(owner, Some(revision), codec.Message)
  case
    codec.encode_changes_with_schema_state(
      [schema_change, shared_change.DataChange(data)],
      context,
      change_context,
      schema.EmptySchema,
    )
  {
    Ok(_) -> Nil
    Error(error) -> panic as { string.inspect(error) }
  }
  let assert Error(types.CorruptData("changes[0].data", _)) =
    codec.encode_changes_with_schema_state(
      [shared_change.DataChange(data), schema_change],
      context,
      change_context,
      schema.EmptySchema,
    )
  Nil
}

pub fn shared_tree_codec_untagged_revisions_round_trip_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, first)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert Ok(#(compressor, second)) = fluid_ids.generate(compressor)
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(first_revision) = fluid_ids.decompress(compressor, first)
  let assert Ok(second_revision) = fluid_ids.decompress(compressor, second)
  let encoded =
    json.object([
      #("changes", json.array([], fn(value) { value })),
      #(
        "revisions",
        json.array(
          [
            json.object([#("revision", json.int(0))]),
            json.object([
              #("revision", json.int(1)),
              #("rollbackOf", json.int(0)),
            ]),
          ],
          fn(value) { value },
        ),
      ),
    ])
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let change_context = codec.ChangeContext(owner, None, codec.Summary)
  let assert Ok(change_set) =
    codec.decode_modular(encoded, decode_context, change_context)
  change.to_data(change_set).revisions
  |> expect.to_equal([
    change.RevisionInfo(first_revision, None),
    change.RevisionInfo(second_revision, Some(first_revision)),
  ])
  let assert Ok(round_trip) =
    codec.encode_modular(
      change_set,
      codec.EncodeContext(codec.Fluid310, compressor, None),
      change_context,
    )
  codec.decode_modular(round_trip, decode_context, change_context)
  |> expect.to_equal(Ok(change_set))
  let recovery_context =
    codec.ChangeContext(owner, Some(first_revision), codec.Recovery)
  codec.decode_modular(encoded, decode_context, recovery_context)
  |> expect.to_equal(Ok(change_set))
  let encode_context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let assert Ok(recovered) =
    codec.encode_modular(change_set, encode_context, recovery_context)
  codec.decode_modular(recovered, decode_context, recovery_context)
  |> expect.to_equal(Ok(change_set))
  [codec.Message, codec.Summary]
  |> list.each(fn(purpose) {
    let context = codec.ChangeContext(owner, Some(first_revision), purpose)
    codec.decode_modular(recovered, decode_context, context)
    |> expect.to_be_error()
    codec.encode_modular(change_set, encode_context, context)
    |> expect.to_be_error()
    Nil
  })
}

pub fn shared_tree_codec_rejects_tagged_revision_mismatch_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, first)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert Ok(#(compressor, _)) = fluid_ids.generate(compressor)
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(first_revision) = fluid_ids.decompress(compressor, first)
  let encoded =
    json.object([
      #("changes", json.array([], fn(value) { value })),
      #(
        "revisions",
        json.array([json.object([#("revision", json.int(1))])], fn(value) {
          value
        }),
      ),
    ])
  let assert Error(types.CorruptData(_, _)) =
    codec.decode_modular(
      encoded,
      codec.DecodeContext(codec.Fluid310, compressor),
      codec.ChangeContext(owner, Some(first_revision), codec.Message),
    )
  Nil
}

pub fn shared_tree_codec_rejects_unknown_message_version_test() {
  let owner = session(session_a)
  let context = codec.DecodeContext(codec.Fluid310, fluid_ids.new(owner))
  let assert Error(types.UnsupportedFormat("Message", "6")) =
    codec.decode_message(
      "{\"revision\":0,\"originatorId\":\"10000000-0000-4000-8000-000000000001\",\"changeset\":[],\"version\":6}",
      context,
    )
  Nil
}

pub fn shared_tree_codec_sequence_refusal_diagnostics_test() {
  let owner = session(session_a)
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.to_op(compressor, local)
  let prefix =
    "{\"revision\":"
    <> int.to_string(fluid_ids.op_id_to_int(revision))
    <> ",\"originatorId\":\""
    <> session_a
    <> "\",\"changeset\":[{\"data\":{\"maxId\":2,\"changes\":"
  let suffix = "}}],\"version\":7}"
  [
    #(
      "malformed-sequence-payload",
      "[{\"fieldKey\":\"sequencePayload\",\"fieldKind\":\"Sequence\",\"change\":\"not-an-array\"}]",
      ["changes[0].change", "expected an array"],
    ),
    #(
      "malformed-range-count",
      "[{\"fieldKey\":\"sequenceCount\",\"fieldKind\":\"Sequence\",\"change\":[{\"count\":0}]}]",
      ["change[0].count", "positive integer"],
    ),
    #(
      "missing-range-endpoint",
      "[{\"fieldKey\":\"sequenceEndpoint\",\"fieldKind\":\"Sequence\",\"change\":[{\"count\":1,\"cellId\":0,\"effect\":{\"moveIn\":{\"id\":0,\"finalEndpoint\":[]}}}]}]",
      ["finalEndpoint", "atom"],
    ),
    #(
      "bad-child-ownership",
      "[{\"fieldKey\":\"sequenceOwnership\",\"fieldKind\":\"Sequence\",\"change\":[{\"count\":1,\"effect\":{\"moveOut\":{\"id\":0}}},{\"count\":1,\"effect\":{\"moveOut\":{\"id\":0}}}]}]",
      ["cross-field ownership", "overlap"],
    ),
    #(
      "invalid-sequence-content",
      "[{\"fieldKey\":\"sequenceContent\",\"fieldKind\":\"Sequence\",\"change\":[{\"count\":1,\"changes\":{\"content\":{\"kind\":\"unknown\"}}}]}]",
      [".change[0].changes", "unknown property content"],
    ),
  ]
  |> list.each(fn(entry) {
    let assert Error(error) =
      codec.decode_message(
        prefix <> entry.1 <> suffix,
        codec.DecodeContext(codec.Fluid310, compressor),
      )
    let diagnostic = string.inspect(error)
    entry.2
    |> list.each(fn(term) {
      case string.contains(diagnostic, term) {
        True -> Nil
        False -> panic as { entry.0 <> ": " <> diagnostic }
      }
    })
  })
}

fn scenario_message(
  id: String,
  message_index: Int,
) -> Result(#(String, String, String, List(json.Json)), Nil) {
  let allocation_decoder =
    decode.at(["contents", "contents"], decode.dynamic)
    |> decode.map(wire.dynamic_to_json)
  let scenario_decoder = {
    use scenario_id <- decode.field("id", decode.string)
    use session <- decode.field("session", decode.string)
    use compressor <- decode.field("compressor", decode.string)
    use allocations <- decode.field(
      "allocationMessages",
      decode.list(allocation_decoder),
    )
    use messages <- decode.field("messages", decode.list(decode.string))
    decode.success(#(scenario_id, session, compressor, allocations, messages))
  }
  let assert Ok(fixture) = fixtures.load("tree-codecs")
  let fixtures.Case(input:, ..) = fixture
  let input_decoder = {
    use scenarios <- decode.field("scenarios", decode.list(scenario_decoder))
    decode.success(scenarios)
  }
  let assert Ok(scenarios) = json.parse(json.to_string(input), input_decoder)
  let assert Ok(#(_, session, compressor, allocations, messages)) =
    list.find(
      scenarios,
      fn(scenario: #(String, String, String, List(json.Json), List(String))) {
        scenario.0 == id
      },
    )
  let assert Ok(raw) = list_get(messages, message_index)
  Ok(#(raw, session, compressor, allocations))
}

fn list_get(values: List(value), index: Int) -> Result(value, Nil) {
  case index, values {
    0, [value, ..] -> Ok(value)
    index, [_, ..rest] if index > 0 -> list_get(rest, index - 1)
    _, _ -> Error(Nil)
  }
}
