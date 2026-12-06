import gleam/bit_array
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect
import watershed/fluid_ids
import watershed/json_ot.{
  type JsonValue, NInt, VArray, VNumber, VObject, VString,
}

fn summary_history_semantics_equal(
  left: summary.EditManagerSummary,
  right: summary.EditManagerSummary,
) -> Bool {
  let summary.EditManagerSummary(left_trunk, left_peers) = left
  let summary.EditManagerSummary(right_trunk, right_peers) = right
  list.length(left_trunk) == list.length(right_trunk)
  && list.all(list.zip(left_trunk, right_trunk), fn(pair) {
    summary_commit_semantics_equal(pair.0, pair.1)
  })
  && list.length(left_peers) == list.length(right_peers)
  && list.all(list.zip(left_peers, right_peers), fn(pair) {
    pair.0.session == pair.1.session
    && pair.0.base == pair.1.base
    && list.length(pair.0.commits) == list.length(pair.1.commits)
    && list.all(list.zip(pair.0.commits, pair.1.commits), fn(commits) {
      summary_commit_semantics_equal(commits.0, commits.1)
    })
  })
}

fn summary_commit_semantics_equal(
  left: summary.SummaryCommit,
  right: summary.SummaryCommit,
) -> Bool {
  left.sequence_number == right.sequence_number
  && left.index_in_batch == right.index_in_batch
  && left.commit.revision == right.commit.revision
  && left.commit.originator == right.commit.originator
  && left.commit.custom_metadata == right.commit.custom_metadata
  && tree_changes_semantics_equal(left.commit.changes, right.commit.changes)
}

fn tree_changes_semantics_equal(
  left: List(shared_change.TreeChange),
  right: List(shared_change.TreeChange),
) -> Bool {
  list.length(left) == list.length(right)
  && list.all(list.zip(left, right), fn(pair) {
    case pair {
      #(shared_change.DataChange(left), shared_change.DataChange(right)) ->
        change.to_data(left) == change.to_data(right)
      #(
        shared_change.SchemaChange(left_before, left_after, left_inverse),
        shared_change.SchemaChange(right_before, right_after, right_inverse),
      ) ->
        left_before == right_before
        && left_after == right_after
        && left_inverse == right_inverse
      _ -> False
    }
  })
}

import watershed/tree/change
import watershed/tree/codec
import watershed/tree/codec/summary
import watershed/tree/fixtures
import watershed/tree/forest
import watershed/tree/runtime as tree_runtime
import watershed/tree/schema
import watershed/tree/shared_change
import watershed/tree/summary as tree_summary
import watershed/tree/types
import watershed/tree_kernel
import watershed/wire/fluid_summary

fn summary_fixture(
  id: String,
) -> #(fluid_summary.SummaryEntry, fluid_ids.SessionId, fluid_ids.Compressor) {
  let assert Ok(fixtures.Case(input: input, ..)) = fixtures.load("tree-codecs")
  let assert Ok(VObject(input)) = json_ot.parse_json(json.to_string(input))
  let assert Ok(VArray(summaries)) = list.key_find(input, "summaries")
  let assert Ok(VObject(found)) =
    list.find(summaries, fn(value) {
      let assert VObject(members) = value
      list.key_find(members, "id") == Ok(VString(id))
    })
  let assert Ok(VString(session_raw)) = list.key_find(found, "session")
  let assert Ok(source_session) = fluid_ids.session_id(session_raw)
  let assert Ok(fresh_session) =
    fluid_ids.session_id("30000000-0000-4000-8000-000000000003")
  let assert Ok(VString(compressor_raw)) = list.key_find(found, "compressor")
  let #(session, compressor) = case
    fluid_ids.deserialize(json.string(compressor_raw), source_session)
  {
    Ok(value) -> #(source_session, value)
    Error(fluid_ids.SessionMismatch) -> {
      let assert Ok(value) =
        fluid_ids.deserialize(json.string(compressor_raw), fresh_session)
      #(fresh_session, value)
    }
    Error(error) -> panic as { string.inspect(error) }
  }
  let assert Ok(encoded) = list.key_find(found, "summary")
  #(decode_summary_entry(encoded), session, compressor)
}

fn array_summary_fixture(
  id: String,
) -> #(fluid_summary.SummaryEntry, fluid_ids.SessionId, fluid_ids.Compressor) {
  let assert Ok(fixtures.Case(input: input, ..)) = fixtures.load("array-codecs")
  let assert Ok(VObject(input)) = json_ot.parse_json(json.to_string(input))
  let assert Ok(VArray(scenarios)) = list.key_find(input, "scenarios")
  let assert Ok(VObject(found)) =
    list.find(scenarios, fn(value) {
      let assert VObject(members) = value
      list.key_find(members, "id") == Ok(VString(id))
    })
  let assert Ok(encoded) = list.key_find(found, "encodedSummary")
  let assert Ok(VObject(context)) = list.key_find(found, "decodeContext")
  let assert Ok(VString(session_raw)) = list.key_find(context, "sessionId")
  let assert Ok(session) = fluid_ids.session_id(session_raw)
  let assert Ok(VString(compressor_raw)) = list.key_find(context, "compressor")
  let assert Ok(compressor) =
    fluid_ids.deserialize(json.string(compressor_raw), session)
  #(decode_summary_entry(encoded), session, compressor)
}

fn identifier_summary_fixture(
  id: String,
) -> #(fluid_summary.SummaryEntry, fluid_ids.SessionId, fluid_ids.Compressor) {
  let assert Ok(fixtures.Case(input: input, ..)) =
    fixtures.load("identifier-persistence")
  let assert Ok(VObject(input)) = json_ot.parse_json(json.to_string(input))
  let assert Ok(VArray(scenarios)) = list.key_find(input, "scenarios")
  let assert Ok(VObject(found)) =
    list.find(scenarios, fn(value) {
      let assert VObject(members) = value
      list.key_find(members, "id") == Ok(VString(id))
    })
  let assert Ok(VArray(actions)) = list.key_find(found, "actions")
  let assert Ok(VObject(load)) =
    list.find(actions, fn(value) {
      let assert VObject(members) = value
      list.key_find(members, "op") == Ok(VString("load-summary"))
    })
  let assert Ok(encoded) = list.key_find(load, "summary")
  let assert Ok(VString(compressor_raw)) = list.key_find(load, "compressor")
  let assert Ok(fresh_session) =
    fluid_ids.session_id("22222222-2222-4222-8222-222222222222")
  let assert Ok(compressor) =
    fluid_ids.deserialize(json.string(compressor_raw), fresh_session)
  #(decode_summary_entry(encoded), fresh_session, compressor)
}

fn decode_summary_entry(value: JsonValue) -> fluid_summary.SummaryEntry {
  let assert VObject(members) = value
  let assert Ok(VNumber(NInt(kind))) = list.key_find(members, "type")
  case kind {
    1 -> {
      let assert Ok(VObject(tree)) = list.key_find(members, "tree")
      fluid_summary.SummaryTree(
        list.map(tree, fn(entry) { #(entry.0, decode_summary_entry(entry.1)) }),
      )
    }
    2 -> {
      let assert Ok(VString(content)) = list.key_find(members, "content")
      fluid_summary.SummaryBlob(<<content:utf8>>)
    }
    _ -> panic as "unsupported fixture summary entry"
  }
}

pub fn shared_tree_summary_decodes_identifier_forest_and_history_test() {
  let #(entry, session, compressor) = identifier_summary_fixture("summary-tail")
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Ok(decoded) = summary.decode(entry, None, session, context)
  let assert summary.TreeSummaryData(
    _,
    summary.ForestSummary(fields),
    summary.DetachedFieldIndex([], 0),
    summary.EditManagerSummary(
      [
        summary.SummaryCommit(
          codec.WireCommit(
            changes: [
              shared_change.SchemaChange(_, _, False),
              shared_change.DataChange(initial),
              shared_change.SchemaChange(_, _, False),
            ],
            ..,
          ),
          Some(2),
          None,
        ),
      ],
      [],
    ),
  ) = decoded
  let assert Ok([root]) = list.key_find(fields, "rootFieldKey")
  let assert types.ObjectValue(_, root_fields) = root
  let assert Ok(types.ObjectValue(_, child_fields)) =
    list.key_find(root_fields, "child")
  list.key_find(child_fields, "id")
  |> expect.to_equal(
    Ok(types.StringValue("10000000-0000-4000-8000-000000000004")),
  )
  let initial = change.to_data(initial)
  let assert [forest.Build(_, [history_root])] = initial.builds
  history_root |> expect.to_equal(root)
  let encode_context =
    codec.EncodeContext(codec.Fluid310, compressor, Some(decoded.schema))
  let assert Ok(encoded) = summary.encode(decoded, session, encode_context)
  let assert Ok(round_trip) = summary.decode(encoded, None, session, context)
  let summary.TreeSummaryData(_, round_trip_forest, _, round_trip_history) =
    round_trip
  round_trip_forest |> expect.to_equal(decoded.forest)
  summary_history_semantics_equal(round_trip_history, decoded.history)
  |> expect.to_be_true()
}

pub fn shared_tree_summary_preserves_historical_identifier_context_test() {
  let #(entry, session, compressor) = identifier_summary_fixture("summary-tail")
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let base_result = summary.decode(entry, None, session, context)
  base_result |> expect.to_be_ok()
  let assert Ok(summary.TreeSummaryData(before, forest, detached, base_history)) =
    base_result
  let summary.EditManagerSummary(base_trunk, base_peers) = base_history
  base_trunk |> list.length |> expect.to_equal(1)
  base_peers |> expect.to_equal([])
  let assert Ok(initial_commit) = list.first(base_trunk)
  let summary.SummaryCommit(
    codec.WireCommit(
      revision: initial_revision,
      originator: originator,
      changes: initial_changes,
      ..,
    ),
    _,
    _,
  ) = initial_commit
  initial_changes |> list.length |> expect.to_equal(3)
  initial_changes
  |> list.any(fn(item) {
    case item {
      shared_change.DataChange(_) -> True
      _ -> False
    }
  })
  |> expect.to_be_true()
  let after_raw =
    before
    |> schema.stored_to_json
    |> json.to_string
    |> string.replace("\"Identifier\"", "\"Value\"")
  let after_result = schema.stored_from_string(after_raw)
  after_result |> expect.to_be_ok()
  let assert Ok(after) = after_result
  let widen_result = fluid_ids.generate(compressor)
  widen_result |> expect.to_be_ok()
  let assert Ok(#(compressor, widen_local)) = widen_result
  let peer_result = fluid_ids.generate(compressor)
  peer_result |> expect.to_be_ok()
  let assert Ok(#(compressor, peer_local)) = peer_result
  let #(compressor, range) = fluid_ids.take_creation_range(compressor)
  let range = case range {
    Some(range) -> range
    None -> panic as "historical summary generated no creation range"
  }
  let finalize_result = fluid_ids.finalize(compressor, range)
  finalize_result |> expect.to_be_ok()
  let assert Ok(compressor) = finalize_result
  let widen_revision_result = fluid_ids.decompress(compressor, widen_local)
  widen_revision_result |> expect.to_be_ok()
  let assert Ok(widen_revision) = widen_revision_result
  let peer_revision_result = fluid_ids.decompress(compressor, peer_local)
  peer_revision_result |> expect.to_be_ok()
  let assert Ok(peer_revision) = peer_revision_result
  let peer_order_result =
    codec.identity_order([initial_revision, peer_revision], compressor, "peer")
  peer_order_result |> expect.to_be_ok()
  let assert Ok(peer_order) = peer_order_result
  let peer_data_result =
    change.from_data(
      change.ChangeData(
        max_local_id: 0,
        revisions: [change.RevisionInfo(peer_revision, None)],
        fields: [],
        nodes: [],
        parents: [],
        aliases: [],
        builds: [
          forest.Build(types.AtomId(None, 0), [
            types.ObjectValue("org.watershed.shared-tree.identifiers.Point", [
              #("id", types.StringValue("10000000-0000-4000-8000-000000000004")),
              #("label", types.StringValue("peer")),
            ]),
          ]),
        ],
        destroys: [],
        refreshers: [],
        cross_field_keys: [],
        constraint_violation_count: 0,
      ),
      peer_order,
    )
  peer_data_result |> expect.to_be_ok()
  let assert Ok(peer_data) = peer_data_result
  let peer_session = fluid_ids.local_session(compressor)
  let value =
    summary.TreeSummaryData(
      after,
      forest,
      detached,
      summary.EditManagerSummary(
        [
          initial_commit,
          summary.SummaryCommit(
            codec.WireCommit(
              widen_revision,
              originator,
              [
                shared_change.SchemaChange(
                  schema.FixedSchema(before),
                  schema.FixedSchema(after),
                  False,
                ),
              ],
              None,
            ),
            Some(3),
            None,
          ),
        ],
        [
          summary.PeerBranch(
            peer_session,
            summary.StableRevision(initial_revision),
            [
              summary.SummaryCommit(
                codec.WireCommit(
                  peer_revision,
                  peer_session,
                  [shared_change.DataChange(peer_data)],
                  None,
                ),
                None,
                None,
              ),
            ],
          ),
        ],
      ),
    )
  let encode_context =
    codec.EncodeContext(codec.Fluid310, compressor, Some(after))
  let encoded_result = summary.encode(value, session, encode_context)
  encoded_result |> expect.to_be_ok()
  let assert Ok(encoded) = encoded_result
  let decoded_result =
    summary.decode(
      encoded,
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  decoded_result |> expect.to_be_ok()
  let assert Ok(decoded) = decoded_result
  let summary.TreeSummaryData(decoded_schema, _, _, decoded_history) = decoded
  let summary.EditManagerSummary(decoded_trunk, decoded_peers) = decoded_history
  decoded_schema |> expect.to_equal(after)
  decoded_trunk |> list.length |> expect.to_equal(2)
  decoded_peers |> list.length |> expect.to_equal(1)
  let assert Ok(decoded_peer) = list.first(decoded_peers)
  decoded_peer.base
  |> expect.to_equal(summary.StableRevision(initial_revision))
  decoded_peer.commits |> list.length |> expect.to_equal(1)
  let assert Ok(peer_commit) = list.first(decoded_peer.commits)
  let summary.SummaryCommit(
    codec.WireCommit(changes: peer_changes, ..),
    peer_sequence,
    peer_index,
  ) = peer_commit
  peer_sequence |> expect.to_equal(None)
  peer_index |> expect.to_equal(None)
  peer_changes |> list.length |> expect.to_equal(1)
  let peer_data = case list.first(peer_changes) {
    Ok(shared_change.DataChange(peer_data)) -> peer_data
    _ -> panic as "peer history did not retain its data change"
  }
  let peer_data = change.to_data(peer_data)
  peer_data.builds |> list.length |> expect.to_equal(1)
  let assert Ok(peer_build) = list.first(peer_data.builds)
  let forest.Build(_, peer_trees) = peer_build
  peer_trees |> list.length |> expect.to_equal(1)
  let assert Ok(peer_root) = list.first(peer_trees)
  let peer_fields = case peer_root {
    types.ObjectValue(_, fields) -> fields
    _ -> panic as "peer build root was not an object"
  }
  list.key_find(peer_fields, "id")
  |> expect.to_equal(
    Ok(types.StringValue("10000000-0000-4000-8000-000000000004")),
  )
  let assert Ok(before_corruption) = fluid_ids.serialize(compressor, True)
  let corrupted = corrupt_edit_manager_identifier(encoded)
  case
    summary.decode(
      corrupted,
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  {
    Error(_) -> Nil
    Ok(_) -> panic as "corrupt Identifier summary was accepted"
  }
  fluid_ids.serialize(compressor, True)
  |> expect.to_equal(Ok(before_corruption))
}

pub fn shared_tree_summary_decodes_initial_bootstrap_test() {
  let #(entry, session, compressor) = summary_fixture("initial")
  let assert Ok(summary.TreeSummaryData(
    _,
    summary.ForestSummary(fields),
    summary.DetachedFieldIndex([], 0),
    summary.EditManagerSummary(
      [
        summary.SummaryCommit(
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
            None,
          ),
          Some(2),
          None,
        ),
      ],
      [],
    ),
  )) =
    summary.decode(
      entry,
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  list.map(fields, fn(field) { field.0 })
  |> expect.to_equal(["rootFieldKey"])
}

fn corrupt_edit_manager_identifier(
  entry: fluid_summary.SummaryEntry,
) -> fluid_summary.SummaryEntry {
  let assert fluid_summary.SummaryTree(root) = entry
  let assert Ok(fluid_summary.SummaryTree(indexes)) =
    list.key_find(root, "indexes")
  let assert Ok(fluid_summary.SummaryTree(edit_manager)) =
    list.key_find(indexes, "EditManager")
  let assert Ok(fluid_summary.SummaryBlob(bytes)) =
    list.key_find(edit_manager, "String")
  let assert Ok(raw) = bit_array.to_string(bytes)
  let corrupted =
    raw
    |> string.replace(
      "\"data\":[[0,3,\"peer\"]]",
      "\"data\":[[0,9007199254740991,\"peer\"]]",
    )
  case corrupted == raw {
    True -> panic as "Identifier history corruption target was not found"
    False -> Nil
  }
  let edit_manager =
    list.key_set(
      edit_manager,
      "String",
      fluid_summary.SummaryBlob(<<corrupted:utf8>>),
    )
  let indexes =
    list.key_set(
      indexes,
      "EditManager",
      fluid_summary.SummaryTree(edit_manager),
    )
  fluid_summary.SummaryTree(list.key_set(
    root,
    "indexes",
    fluid_summary.SummaryTree(indexes),
  ))
}

pub fn shared_tree_summary_reencodes_initial_bootstrap_with_schema_history_test() {
  let #(entry, session, compressor) = summary_fixture("initial")
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Ok(decoded) = summary.decode(entry, None, session, decode_context)
  let assert Ok(encoded) =
    summary.encode(
      decoded,
      session,
      codec.EncodeContext(codec.Fluid310, compressor, Some(decoded.schema)),
    )
  let assert Ok(reloaded) =
    summary.decode(encoded, None, session, decode_context)
  summary.encode(
    reloaded,
    session,
    codec.EncodeContext(codec.Fluid310, compressor, Some(reloaded.schema)),
  )
  |> expect.to_equal(Ok(encoded))
}

pub fn shared_tree_summary_decodes_dynamic_map_forest_test() {
  let assert Ok(fixtures.Case(raw:, ..)) = fixtures.load("map-history-codecs")
  let assert Ok(VObject(raw)) = json_ot.parse_json(json.to_string(raw))
  let assert Ok(VObject(summary_raw)) = list.key_find(raw, "summary")
  let assert Ok(encoded) = list.key_find(summary_raw, "value")
  let assert Ok(VObject(reload)) = list.key_find(raw, "reload")
  let assert Ok(VString(compressor_raw)) = list.key_find(reload, "compressor")
  let assert Ok(session) =
    fluid_ids.session_id("30000000-0000-4000-8000-000000000003")
  let assert Ok(compressor) =
    fluid_ids.deserialize(json.string(compressor_raw), session)
  let decoded = case
    summary.decode(
      decode_summary_entry(encoded),
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  {
    Ok(value) -> value
    Error(error) -> panic as { string.inspect(error) }
  }
  let summary.TreeSummaryData(
    _,
    summary.ForestSummary(fields),
    _,
    summary.EditManagerSummary(trunk, peers),
  ) = decoded
  let assert Ok([types.ObjectValue(_, [#("items", types.MapValue(_, entries))])]) =
    list.key_find(fields, "rootFieldKey")
  list.is_empty(entries) |> expect.to_be_false
  let commits =
    list.append(trunk, list.flat_map(peers, fn(peer) { peer.commits }))
  commits
  |> list.any(fn(commit) {
    let summary.SummaryCommit(codec.WireCommit(changes: changes, ..), _, _) =
      commit
    changes
    |> list.any(fn(item) {
      case item {
        shared_change.DataChange(value) -> {
          let data = change.to_data(value)
          list.append(data.builds, data.refreshers)
          |> list.flat_map(fn(build) { build.trees })
          |> list.any(contains_map)
        }
        shared_change.SchemaChange(_, _, _) -> False
      }
    })
  })
  |> expect.to_be_true
  let assert Ok(encoded_again) =
    summary.encode(
      decoded,
      session,
      codec.EncodeContext(codec.Fluid310, compressor, Some(decoded.schema)),
    )
  summary.decode(
    encoded_again,
    None,
    session,
    codec.DecodeContext(codec.Fluid310, compressor),
  )
  |> expect.to_equal(Ok(decoded))
}

pub fn shared_tree_summary_restores_dynamic_map_and_continues_editing_test() {
  let assert Ok(fixtures.Case(raw:, ..)) = fixtures.load("map-history-codecs")
  let assert Ok(VObject(raw)) = json_ot.parse_json(json.to_string(raw))
  let assert Ok(VObject(summary_raw)) = list.key_find(raw, "summary")
  let assert Ok(encoded) = list.key_find(summary_raw, "value")
  let assert Ok(VObject(reload)) = list.key_find(raw, "reload")
  let assert Ok(VString(compressor_raw)) = list.key_find(reload, "compressor")
  let assert Ok(session) =
    fluid_ids.session_id("30000000-0000-4000-8000-000000000003")
  let assert Ok(compressor) =
    fluid_ids.deserialize(json.string(compressor_raw), session)
  let assert Ok(decoded) =
    summary.decode(
      decode_summary_entry(encoded),
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  let summary.TreeSummaryData(
    stored,
    _,
    _,
    summary.EditManagerSummary(trunk, _),
  ) = decoded
  let assert Ok(summary.SummaryCommit(_, Some(sequence_number), _)) =
    list.last(trunk)
  let assert Ok(view_id) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(snapshot) =
    tree_summary.from_wire(decoded, view_id, compressor, sequence_number, 0)
  let assert Ok(view) = schema.view_from_json(schema.stored_to_json(stored))
  let assert Ok(state) =
    tree_runtime.restore(snapshot, view_id, view, compressor)
  let assert Ok(#(state, _, _, _)) =
    tree_runtime.author_edit(
      state,
      types.MapSet(["items"], "after-reload", types.BooleanValue(True)),
      compressor,
    )
  tree_kernel.read(state, ["items", "after-reload"])
  |> expect.to_equal(Ok(Some(types.BooleanValue(True))))
}

fn contains_map(value: types.TreeValue) -> Bool {
  case value {
    types.MapValue(_, _) -> True
    types.ObjectValue(_, fields) ->
      list.any(fields, fn(field) { contains_map(field.1) })
    _ -> False
  }
}

pub fn shared_tree_summary_restores_and_reexports_retained_history_test() {
  let #(entry, session, compressor) = summary_fixture("settled-detached")
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Ok(decoded) = summary.decode(entry, None, session, context)
  let assert Ok(view_id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000012")
  let assert Ok(snapshot) =
    tree_summary.from_wire(decoded, view_id, compressor, 8, 7)
  let #(_, data, history) = tree_kernel.snapshot_parts(snapshot)
  data.next_detached_root_id |> expect.to_equal(5)
  history.sequence_number |> expect.to_equal(8)
  history.minimum_sequence_number |> expect.to_equal(7)
  list.length(history.peers) |> expect.to_equal(1)
  let assert Ok(output) = tree_summary.to_wire(snapshot)
  output.forest |> expect.to_equal(decoded.forest)
  output.detached |> expect.to_equal(decoded.detached)
  summary_history_semantics_equal(output.history, decoded.history)
  |> expect.to_be_true
}

pub fn shared_tree_summary_restores_initial_schema_commit_test() {
  let #(entry, session, compressor) = summary_fixture("initial")
  let assert Ok(decoded) =
    summary.decode(
      entry,
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  let assert Ok(view_id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000012")
  let assert Ok(snapshot) =
    tree_summary.from_wire(decoded, view_id, compressor, 2, 0)
  let assert Ok(view) =
    schema.view_from_json(schema.stored_to_json(decoded.schema))
  let assert Ok(state) =
    tree_runtime.restore(snapshot, view_id, view, compressor)
  let assert Ok(resnapshot) = tree_kernel.snapshot(state)
  let assert Ok(written) = tree_summary.to_wire(resnapshot)
  written |> expect.to_equal(decoded)
}

pub fn shared_tree_summary_excludes_pending_array_edits_test() {
  let #(entry, session, compressor) = array_summary_fixture("retained-history")
  let assert Ok(decoded) =
    summary.decode(
      entry,
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  let summary.TreeSummaryData(
    stored,
    _,
    _,
    summary.EditManagerSummary(trunk, _),
  ) = decoded
  let assert Ok(summary.SummaryCommit(_, Some(sequence_number), _)) =
    list.last(trunk)
  let assert Ok(view_id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000012")
  let assert Ok(snapshot) =
    tree_summary.from_wire(decoded, view_id, compressor, sequence_number, 0)
  let assert Ok(view) = schema.view_from_json(schema.stored_to_json(stored))
  let assert Ok(state) =
    tree_runtime.restore(snapshot, view_id, view, compressor)
  let assert Ok(#(state, _, _, _)) =
    tree_runtime.author_edit(
      state,
      types.ArrayInsert(["left"], 0, [types.StringValue("pending")]),
      compressor,
    )
  let assert Ok(Some(types.ArrayValue(_, visible))) =
    tree_kernel.read(state, ["left"])
  list.first(visible) |> expect.to_equal(Ok(types.StringValue("pending")))
  tree_kernel.history_view(state).pending
  |> list.length
  |> expect.to_equal(1)
  let assert Ok(sequenced) = tree_kernel.snapshot(state)
  let assert Ok(written) = tree_summary.to_wire(sequenced)
  written |> expect.to_equal(decoded)
}

pub fn shared_tree_summary_decodes_settled_history_and_repairs_test() {
  let #(entry, session, compressor) = summary_fixture("settled-detached")
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let decoded = case summary.decode(entry, None, session, context) {
    Ok(value) -> value
    Error(error) -> panic as { string.inspect(error) }
  }
  let summary.TreeSummaryData(
    stored,
    summary.ForestSummary(fields),
    summary.DetachedFieldIndex(detached, max_id),
    summary.EditManagerSummary(trunk, branches),
  ) = decoded
  max_id |> expect.to_equal(4)
  list.map(trunk, fn(commit) {
    let summary.SummaryCommit(_, sequence, index) = commit
    #(sequence, index)
  })
  |> expect.to_equal([#(Some(4), None), #(Some(6), None)])
  list.length(branches) |> expect.to_equal(1)
  let #(base, commits) = case list.first(branches) {
    Ok(summary.PeerBranch(_, base, commits)) -> #(base, commits)
    Error(_) -> panic as "missing peer branch"
  }
  base |> expect.to_equal(summary.RootRevision)
  list.map(commits, fn(commit) {
    let summary.SummaryCommit(_, sequence, index) = commit
    #(sequence, index)
  })
  |> expect.to_equal([#(None, None)])
  list.map(fields, fn(field) { field.0 })
  |> expect.to_equal(["rootFieldKey", "repair-2", "repair-4"])
  list.map(detached, fn(item) { #(item.minor, item.root) })
  |> expect.to_equal([#(1, 2), #(1, 4)])

  let encoded = case
    summary.encode(
      decoded,
      session,
      codec.EncodeContext(codec.Fluid310, compressor, Some(stored)),
    )
  {
    Ok(value) -> value
    Error(error) -> panic as { string.inspect(error) }
  }
  let assert Ok(reloaded) = summary.decode(encoded, None, session, context)
  summary.encode(
    reloaded,
    session,
    codec.EncodeContext(codec.Fluid310, compressor, Some(reloaded.schema)),
  )
  |> expect.to_equal(Ok(encoded))
}

pub fn shared_tree_summary_decodes_grouped_detached_ranges_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(#(compressor, _)) = fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Ok(summary.DetachedFieldIndex(entries, 3)) =
    summary.decode_detached(
      raw_json("{\"version\":2,\"data\":[[0,[[1,2],[2,3]]]],\"maxId\":3}"),
      owner,
      context,
    )
  list.map(entries, fn(entry) { #(entry.minor, entry.root) })
  |> expect.to_equal([#(1, 2), #(2, 3)])
}

pub fn shared_tree_summary_rejects_invalid_detached_index_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(#(compressor, _)) = fluid_ids.new(owner) |> fluid_ids.generate
  let context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Error(_) =
    summary.decode_detached(
      raw_json("{\"version\":2,\"data\":[[-1,0,1]],\"maxId\":1}"),
      owner,
      context,
    )
  let assert Error(_) =
    summary.decode_detached(
      raw_json(
        "{\"version\":2,\"data\":[[\"root\",0,2],[\"root\",1,2]],\"maxId\":2}",
      ),
      owner,
      context,
    )
  Nil
}

pub fn shared_tree_summary_rejects_handles_and_wrong_versions_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(#(compressor, _)) = fluid_ids.new(owner) |> fluid_ids.generate
  let assert Error(_) =
    summary.decode(
      fluid_summary.SummaryHandle("/indexes", fluid_summary.TreeHandle),
      None,
      owner,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  let #(entry, session, compressor) = summary_fixture("initial")
  let invalid = replace_forest_metadata(entry, "{\"version\":2}")
  let assert Error(_) =
    summary.decode(
      invalid,
      None,
      session,
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  Nil
}

pub fn shared_tree_issue47_maximum_summary_watermark_roundtrips_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let compressor = fluid_ids.new(owner)
  let assert Ok(view_id) =
    fluid_ids.stable_id("00000000-0000-4000-8000-000000000012")
  let assert Ok(stored) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}",
    )
  let maximum = 9_007_199_254_740_991
  let value =
    summary.TreeSummaryData(
      stored,
      summary.ForestSummary([
        #("repair-9007199254740991", [types.StringValue("retained")]),
      ]),
      summary.DetachedFieldIndex(
        [
          summary.DetachedField(summary.RootRevision, 0, maximum),
        ],
        maximum,
      ),
      summary.EditManagerSummary([], []),
    )
  let assert Ok(view) = schema.view_from_json(schema.stored_to_json(stored))
  list.each([-2, -1, maximum + 1], fn(invalid) {
    tree_summary.from_wire(
      summary.TreeSummaryData(
        ..value,
        detached: summary.DetachedFieldIndex([], invalid),
      ),
      view_id,
      compressor,
      0,
      0,
    )
    |> expect.to_be_error
  })
  list.each(
    [
      value,
      summary.TreeSummaryData(
        ..value,
        forest: summary.ForestSummary([]),
        detached: summary.DetachedFieldIndex([], maximum),
      ),
    ],
    fn(value) {
      let assert Ok(encoded) =
        summary.encode(
          value,
          owner,
          codec.EncodeContext(codec.Fluid310, compressor, Some(stored)),
        )
      let assert Ok(decoded) =
        summary.decode(
          encoded,
          None,
          owner,
          codec.DecodeContext(codec.Fluid310, compressor),
        )
      let assert Ok(snapshot) =
        tree_summary.from_wire(decoded, view_id, compressor, 0, 0)
      let #(_, data, _) = tree_kernel.snapshot_parts(snapshot)
      data.next_detached_root_id |> expect.to_equal(-1)
      let assert Ok(state) =
        tree_runtime.restore(snapshot, view_id, view, compressor)
      let assert Ok(snapshot) = tree_kernel.snapshot(state)
      tree_summary.to_wire(snapshot) |> expect.to_equal(Ok(value))
    },
  )
}

pub fn shared_tree_summary_accepts_absent_optional_root_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let compressor = fluid_ids.new(owner)
  let assert Ok(stored) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}",
    )
  let value =
    summary.TreeSummaryData(
      stored,
      summary.ForestSummary([]),
      summary.DetachedFieldIndex([], 0),
      summary.EditManagerSummary([], []),
    )
  let assert Ok(encoded) =
    summary.encode(
      value,
      owner,
      codec.EncodeContext(codec.Fluid310, compressor, Some(stored)),
    )
  summary.decode(
    encoded,
    None,
    owner,
    codec.DecodeContext(codec.Fluid310, compressor),
  )
  |> expect.to_equal(Ok(value))
}

pub fn shared_tree_summary_rejects_missing_and_extra_repairs_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let compressor = fluid_ids.new(owner)
  let assert Ok(stored) =
    schema.stored_from_string(
      "{\"version\":2,\"nodes\":{\"com.fluidframework.leaf.string\":{\"kind\":{\"leaf\":1}}},\"root\":{\"kind\":\"Optional\",\"types\":[\"com.fluidframework.leaf.string\"]}}",
    )
  let context = codec.EncodeContext(codec.Fluid310, compressor, Some(stored))
  let missing =
    summary.TreeSummaryData(
      stored,
      summary.ForestSummary([]),
      summary.DetachedFieldIndex(
        [
          summary.DetachedField(summary.RootRevision, 0, 1),
        ],
        1,
      ),
      summary.EditManagerSummary([], []),
    )
  let assert Error(_) = summary.encode(missing, owner, context)
  let extra =
    summary.TreeSummaryData(
      stored,
      summary.ForestSummary([
        #("repair-1", [types.StringValue("orphan")]),
      ]),
      summary.DetachedFieldIndex([], 1),
      summary.EditManagerSummary([], []),
    )
  let assert Error(_) = summary.encode(extra, owner, context)
  Nil
}

pub fn shared_tree_summary_preserves_batch_positions_and_metadata_test() {
  let #(entry, session, compressor) = summary_fixture("settled-detached")
  let decode_context = codec.DecodeContext(codec.Fluid310, compressor)
  let assert Ok(summary.TreeSummaryData(
    stored,
    _,
    _,
    summary.EditManagerSummary([first, second], branches),
  )) = summary.decode(entry, None, session, decode_context)
  let summary.SummaryCommit(first_commit, _, _) = first
  let codec.WireCommit(revision, originator, changes, _) = first_commit
  let metadata =
    codec.CustomMetadata(
      Some(json.object([#("source", json.string("native"))])),
      [codec.CustomMetadata(None, [])],
    )
  let history =
    summary.EditManagerSummary(
      [
        summary.SummaryCommit(
          codec.WireCommit(revision, originator, changes, Some(metadata)),
          Some(6),
          Some(0),
        ),
        summary.SummaryCommit(second.commit, Some(6), Some(1)),
      ],
      branches,
    )
  let encode_context =
    codec.EncodeContext(codec.Fluid310, compressor, Some(stored))
  let assert Ok(encoded) = summary.encode_edit_manager(history, encode_context)
  summary.decode_edit_manager(encoded, decode_context)
  |> expect.to_equal(Ok(history))

  let invalid =
    summary.EditManagerSummary(
      [
        summary.SummaryCommit(first_commit, Some(6), None),
        summary.SummaryCommit(second.commit, Some(6), Some(0)),
      ],
      branches,
    )
  let assert Error(_) = summary.encode_edit_manager(invalid, encode_context)
  Nil
}

pub fn shared_tree_summary_peer_base_uses_edit_manager_revision_codec_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(peer) =
    fluid_ids.session_id("20000000-0000-4000-8000-000000000002")
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let commit =
    summary.SummaryCommit(
      codec.WireCommit(revision, owner, [], None),
      Some(1),
      None,
    )
  let history =
    summary.EditManagerSummary([commit], [
      summary.PeerBranch(peer, summary.StableRevision(revision), []),
    ])
  let encode_context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let assert Ok(encoded) = summary.encode_edit_manager(history, encode_context)
  json.to_string(encoded)
  |> string.contains("\"base\":0")
  |> expect.to_be_true
  summary.decode_edit_manager(
    encoded,
    codec.DecodeContext(codec.Fluid310, compressor),
  )
  |> expect.to_equal(Ok(history))
}

pub fn shared_tree_summary_finalized_detached_major_uses_op_space_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let detached =
    summary.DetachedFieldIndex(
      [summary.DetachedField(summary.StableRevision(revision), 0, 1)],
      1,
    )
  let assert Ok(encoded) =
    summary.encode_detached(
      detached,
      owner,
      codec.EncodeContext(codec.Fluid310, compressor, None),
    )
  json.to_string(encoded)
  |> string.contains("\"data\":[[0,0,1]]")
  |> expect.to_be_true
  summary.decode_detached(
    encoded,
    owner,
    codec.DecodeContext(codec.Fluid310, compressor),
  )
  |> expect.to_equal(Ok(detached))
}

pub fn shared_tree_summary_rejects_peer_base_missing_from_trunk_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(peer) =
    fluid_ids.session_id("20000000-0000-4000-8000-000000000002")
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let history =
    summary.EditManagerSummary([], [
      summary.PeerBranch(peer, summary.StableRevision(revision), []),
    ])
  let assert Error(_) =
    summary.encode_edit_manager(
      history,
      codec.EncodeContext(codec.Fluid310, compressor, None),
    )
  let raw =
    "{\"trunk\":[],\"branches\":[[\""
    <> fluid_ids.session_id_to_string(peer)
    <> "\",{\"base\":0,\"commits\":[]}]],\"version\":7}"
  let assert Error(_) =
    summary.decode_edit_manager(
      raw_json(raw),
      codec.DecodeContext(codec.Fluid310, compressor),
    )
  Nil
}

pub fn shared_tree_summary_rejects_singleton_sequence_bounds_test() {
  let assert Ok(owner) =
    fluid_ids.session_id("10000000-0000-4000-8000-000000000001")
  let assert Ok(#(compressor, local)) =
    fluid_ids.new(owner) |> fluid_ids.generate
  let assert #(compressor, Some(range)) =
    fluid_ids.take_creation_range(compressor)
  let assert Ok(compressor) = fluid_ids.finalize(compressor, range)
  let assert Ok(revision) = fluid_ids.decompress(compressor, local)
  let commit = codec.WireCommit(revision, owner, [], None)
  let context = codec.EncodeContext(codec.Fluid310, compressor, None)
  let unsafe_sequence = 9_007_199_254_740_991 + 1
  let assert Error(_) =
    summary.encode_edit_manager(
      summary.EditManagerSummary(
        [
          summary.SummaryCommit(commit, Some(unsafe_sequence), None),
        ],
        [],
      ),
      context,
    )
  let assert Error(_) =
    summary.encode_edit_manager(
      summary.EditManagerSummary(
        [
          summary.SummaryCommit(commit, Some(1), Some(-1)),
        ],
        [],
      ),
      context,
    )
  Nil
}

fn raw_json(raw: String) -> json.Json {
  let assert Ok(value) = json_ot.parse_json(raw)
  json_ot.to_json(value)
}

fn replace_forest_metadata(
  entry: fluid_summary.SummaryEntry,
  metadata: String,
) -> fluid_summary.SummaryEntry {
  let assert fluid_summary.SummaryTree(root) = entry
  let assert Ok(fluid_summary.SummaryTree(indexes)) =
    list.key_find(root, "indexes")
  let assert Ok(fluid_summary.SummaryTree(forest)) =
    list.key_find(indexes, "Forest")
  let forest =
    list.map(forest, fn(entry) {
      case entry.0 {
        ".metadata" -> #(entry.0, fluid_summary.SummaryBlob(<<metadata:utf8>>))
        _ -> entry
      }
    })
  let indexes =
    list.map(indexes, fn(entry) {
      case entry.0 {
        "Forest" -> #(entry.0, fluid_summary.SummaryTree(forest))
        _ -> entry
      }
    })
  fluid_summary.SummaryTree(
    list.map(root, fn(entry) {
      case entry.0 {
        "indexes" -> #(entry.0, fluid_summary.SummaryTree(indexes))
        _ -> entry
      }
    }),
  )
}
