import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import test_support/expect
import watershed/channel
import watershed/fluid_ids
import watershed/handle
import watershed/json_ot
import watershed/json_ot_kernel
import watershed/map_kernel
import watershed/rich_text_ot
import watershed/rich_text_ot_kernel
import watershed/wire/fluid_document
import watershed/wire/fluid_summary

pub fn issue30_document_summary_roundtrip_retains_both_ot_windows_test() -> Nil {
  let json_a =
    json_ot_kernel.JsonOtWireOperation(0, [
      json_ot.list_insert([json_ot.Index(0)], json_ot.VString("A")),
    ])
  let rich_a =
    rich_text_ot_kernel.RichTextOtWireOperation(
      0,
      rich_text_ot.parse_delta("[{\"insert\":\"A\"}]") |> expect.to_be_ok(),
    )
  let #(j, _) =
    json_ot_kernel.apply_remote(
      json_ot_kernel.from_value(json_ot.VArray([])),
      json_a,
      3,
      0,
    )
    |> expect.to_be_ok()
  let #(r, _) =
    rich_text_ot_kernel.apply_remote(rich_text_ot_kernel.new(), rich_a, 3, 0)
    |> expect.to_be_ok()
  let snapshots = [
    #("watershed/root", channel.MapSnapshot([])),
    #(
      "watershed/json",
      channel.snapshot_at(channel.JsonOtState(j), 7, 0) |> expect.to_be_ok(),
    ),
    #(
      "watershed/rich",
      channel.snapshot_at(channel.RichTextOtState(r), 7, 0) |> expect.to_be_ok(),
    ),
  ]
  let document = fluid_document.native(7, 0, [], snapshots) |> expect.to_be_ok()
  let encoded = fluid_document.encode(document) |> expect.to_be_ok()
  let session =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
    |> expect.to_be_ok()
  let view =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
    |> expect.to_be_ok()
  let decoded =
    fluid_document.decode(encoded, None, session, view) |> expect.to_be_ok()
  let store =
    list.find(fluid_document.datastores(decoded), fn(store) {
      store.id == "watershed"
    })
    |> expect.to_be_ok()
  list.map(store.channels, fn(item) { #(item.id, item.snapshot) })
  |> expect.to_equal(
    list.map(snapshots, fn(pair) {
      #(
        case pair.0 {
          "watershed/root" -> "root"
          "watershed/json" -> "json"
          _ -> "rich"
        },
        pair.1,
      )
    }),
  )
}

pub fn issue30_document_writer_refuses_insufficient_legacy_history_test() -> Nil {
  list.each(
    [
      channel.JsonOtSnapshot(json_ot.VArray([])),
      channel.RichTextOtSnapshot(rich_text_ot.empty_document()),
    ],
    fn(snapshot) {
      fluid_document.native(7, 0, [], [
        #("watershed/root", channel.MapSnapshot([])),
        #("watershed/ot", snapshot),
      ])
      |> expect.to_be_error()
      Nil
    },
  )
}

pub fn map_document_summary_preserves_mixed_key_order_test() {
  let assert Ok(document) =
    map_document([
      #("z", serialized_handle("target")),
      #("10", json.int(10)),
      #("2", serialized_handle("/other/leaf")),
      #("a", json.string("last")),
    ])
  let assert Ok(hierarchy) = fluid_document.encode(document)
  assert_restored_summary_order(hierarchy, ["z", "10", "2", "a"])
}

pub fn map_document_summary_preserves_legacy_inline_order_test() {
  let hierarchy =
    with_map_blobs([
      #(
        "header",
        blob(
          "{\"blobs\":[],\"content\":{\"z\":{\"type\":\"Plain\",\"value\":{\"type\":\"__fluid_handle__\",\"url\":\"target\"}},\"10\":{\"type\":\"Plain\",\"value\":10},\"2\":{\"type\":\"Plain\",\"value\":{\"type\":\"__fluid_handle__\",\"url\":\"/other/leaf\"}},\"a\":{\"type\":\"Plain\",\"value\":\"last\"}}}",
        ),
      ),
    ])
  assert_restored_summary_order(hierarchy, ["2", "10", "z", "a"])
}

pub fn map_document_summary_preserves_external_blob_order_test() {
  let hierarchy =
    with_map_blobs([
      #(
        "header",
        blob(
          "{\"blobs\":[\"ten\",\"two\",\"last\"],\"content\":{\"z\":{\"type\":\"Plain\",\"value\":{\"type\":\"__fluid_handle__\",\"url\":\"target\"}}}}",
        ),
      ),
      #("last", blob("{\"a\":{\"type\":\"Plain\",\"value\":\"last\"}}")),
      #(
        "two",
        blob(
          "{\"2\":{\"type\":\"Plain\",\"value\":{\"type\":\"__fluid_handle__\",\"url\":\"/other/leaf\"}}}",
        ),
      ),
      #("ten", blob("{\"10\":{\"type\":\"Plain\",\"value\":10}}")),
    ])
  assert_restored_summary_order(hierarchy, ["z", "10", "2", "a"])
}

pub fn map_document_summary_preserves_legacy_external_order_test() {
  let hierarchy =
    with_map_blobs([
      #(
        "header",
        blob("{\"blobs\":[\"letters\",\"ten\",\"two\"],\"content\":{}}"),
      ),
      #(
        "letters",
        blob(
          "{\"z\":{\"type\":\"Plain\",\"value\":{\"type\":\"__fluid_handle__\",\"url\":\"target\"}},\"a\":{\"type\":\"Plain\",\"value\":\"last\"}}",
        ),
      ),
      #("ten", blob("{\"10\":{\"type\":\"Plain\",\"value\":10}}")),
      #(
        "two",
        blob(
          "{\"2\":{\"type\":\"Plain\",\"value\":{\"type\":\"__fluid_handle__\",\"url\":\"/other/leaf\"}}}",
        ),
      ),
    ])
  assert_restored_summary_order(hierarchy, ["z", "a", "10", "2"])
}

fn assert_restored_summary_order(
  hierarchy: fluid_summary.SummaryEntry,
  expected_keys: List(String),
) {
  let assert Ok(session) =
    fluid_ids.session_id("70000000-0000-4000-8000-000000000007")
  let assert Ok(view) =
    fluid_ids.stable_id("60000000-0000-4000-8000-000000000006")
  let assert Ok(decoded) = fluid_document.decode(hierarchy, None, session, view)
  let snapshot = root_snapshot(decoded)
  assert_map_order_and_handles(snapshot, expected_keys)
  let assert Ok(restored) = channel.from_snapshot(snapshot, replica: "reader")
  let assert channel.MapState(kernel) = restored
  map_kernel.keys(kernel) |> expect.to_equal(expected_keys)
  let assert Ok(snapshot) = channel.snapshot(restored)
  assert_map_order_and_handles(snapshot, expected_keys)
  let assert Ok(document) = case snapshot {
    channel.MapSnapshot(entries) -> map_document(entries)
    _ -> panic as "restored channel is not a map"
  }
  let assert Ok(encoded) = fluid_document.encode(document)
  let assert Ok(decoded) = fluid_document.decode(encoded, None, session, view)
  assert_map_order_and_handles(root_snapshot(decoded), expected_keys)
}

fn assert_map_order_and_handles(
  snapshot: channel.Snapshot,
  expected_keys: List(String),
) {
  let assert channel.MapSnapshot(entries) = snapshot
  list.map(entries, fn(entry) { entry.0 }) |> expect.to_equal(expected_keys)
  let assert Ok(ten) = list.key_find(entries, "10")
  ten |> expect.to_equal(json.int(10))
  let assert Ok(last) = list.key_find(entries, "a")
  last |> expect.to_equal(json.string("last"))
  list.each([#("z", "/watershed/target"), #("2", "/other/leaf")], fn(pair) {
    let assert Ok(value) = list.key_find(entries, pair.0)
    handle.reference_from_json(value, "/")
    |> result.map(handle.reference_path)
    |> expect.to_equal(Ok(pair.1))
  })
}

fn root_snapshot(document: fluid_document.DocumentSummary) -> channel.Snapshot {
  let assert Ok(store) =
    list.find(fluid_document.datastores(document), fn(store) {
      store.id == "watershed"
    })
  let assert Ok(root) =
    list.find(store.channels, fn(item) { item.id == "root" })
  root.snapshot
}

fn map_document(
  entries: List(#(String, json.Json)),
) -> Result(fluid_document.DocumentSummary, fluid_summary.SummaryError) {
  fluid_document.native(9, 0, [], [
    #("watershed/root", channel.MapSnapshot(entries)),
    #("watershed/target", channel.CounterSnapshot(7)),
    #("other/leaf", channel.CounterSnapshot(8)),
  ])
}

fn serialized_handle(url: String) -> json.Json {
  json.object([
    #("type", json.string("__fluid_handle__")),
    #("url", json.string(url)),
  ])
}

fn blob(raw: String) -> fluid_summary.SummaryEntry {
  fluid_summary.SummaryBlob(<<raw:utf8>>)
}

fn with_map_blobs(
  blobs: List(#(String, fluid_summary.SummaryEntry)),
) -> fluid_summary.SummaryEntry {
  let assert Ok(document) =
    map_document([
      #("z", serialized_handle("target")),
      #("2", serialized_handle("/other/leaf")),
    ])
  let assert Ok(hierarchy) = fluid_document.encode(document)
  let path = [".channels", "watershed", ".channels", "root"]
  let assert fluid_summary.SummaryTree(entries) = entry_at(hierarchy, path)
  let assert Ok(attributes) = list.key_find(entries, ".attributes")
  replace_entry(
    hierarchy,
    path,
    fluid_summary.SummaryTree([#(".attributes", attributes), ..blobs]),
  )
}

fn entry_at(
  tree: fluid_summary.SummaryEntry,
  path: List(String),
) -> fluid_summary.SummaryEntry {
  case path {
    [] -> tree
    [head, ..tail] -> {
      let assert fluid_summary.SummaryTree(entries) = tree
      let assert Ok(child) = list.key_find(entries, head)
      entry_at(child, tail)
    }
  }
}

fn replace_entry(
  tree: fluid_summary.SummaryEntry,
  path: List(String),
  replacement: fluid_summary.SummaryEntry,
) -> fluid_summary.SummaryEntry {
  case path {
    [] -> replacement
    [head, ..tail] -> {
      let assert fluid_summary.SummaryTree(entries) = tree
      let assert Ok(_) = list.key_find(entries, head)
      fluid_summary.SummaryTree(
        list.map(entries, fn(entry) {
          case entry.0 == head {
            True -> #(head, replace_entry(entry.1, tail, replacement))
            False -> entry
          }
        }),
      )
    }
  }
}
