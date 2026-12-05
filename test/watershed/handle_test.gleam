import gleam/json
import gleam/list
import gleam/string
import test_support/expect

import watershed/channel
import watershed/handle
import watershed/map_kernel

pub fn encode_handle_matches_corpus_marker_test() -> Nil {
  // The exact serialized form the TS oracle emits for a handle (see the
  // handle-* corpus fixtures); wire compatibility freezes this byte shape.
  handle.encode_handle("child-a")
  |> json.to_string
  |> expect.to_equal("{\"type\":\"__fluid_handle__\",\"url\":\"/child-a\"}")
}

pub fn encode_parse_handle_test() -> Nil {
  let encoded = handle.encode_handle("tree-abc")
  case handle.parse_handle(encoded) {
    Ok(addr) -> addr |> expect.to_equal("tree-abc")
    Error(_) -> panic as "expected parse_handle to succeed"
  }
}

pub fn issue45_parse_handle_round_trips_routed_addresses_test() -> Nil {
  ["child-a", "watershed/root", "A/nested/child", "A/space%20and%23hash"]
  |> list.each(fn(address) {
    handle.parse_handle(handle.encode_handle(address))
    |> expect.to_equal(Ok(address))
  })
}

pub fn parse_handle_rejects_extra_keys_test() -> Nil {
  let extra =
    json.object([
      #("type", json.string(handle.fluid_handle_type)),
      #("url", json.string("/a")),
      #("x", json.string("y")),
    ])
  case handle.parse_handle(extra) {
    Ok(_) -> panic as "expected extra keys to cause rejection"
    Error(_) -> Nil
  }
}

pub fn collect_handle_addresses_nested_and_dedup_test() -> Nil {
  let a = handle.encode_handle("a")
  let b = handle.encode_handle("b")
  let value =
    json.object([
      #("x", a),
      #("y", json.object([#("inner", a), #("other", b)])),
    ])
  let addrs = handle.collect_handle_addresses(value)
  // deduped, order depends on traversal; we expect both present
  list.length(addrs) |> expect.to_equal(2)
  list.any(addrs, fn(x) { x == "a" }) |> expect.to_be_true()
  list.any(addrs, fn(x) { x == "b" }) |> expect.to_be_true()
}

pub fn issue45_collect_handle_addresses_keeps_nested_routes_test() -> Nil {
  let value =
    json.object([
      #("direct", handle.encode_handle("watershed/root")),
      #(
        "nested",
        json.array(
          [
            handle.encode_handle("watershed/root"),
            json.object([#("child", handle.encode_handle("A/nested/child"))]),
            handle.encode_handle("child-a"),
          ],
          fn(value) { value },
        ),
      ),
    ])
  handle.collect_handle_addresses(value)
  |> list.sort(string.compare)
  |> expect.to_equal(["A/nested/child", "child-a", "watershed/root"])
}

pub fn issue45_channel_discovers_routed_attach_dependencies_test() -> Nil {
  let state =
    channel.MapState(
      map_kernel.from_sequenced([
        #(
          "nested",
          json.array(
            [
              handle.encode_handle("watershed/child"),
              handle.encode_handle("watershed/child"),
            ],
            fn(value) { value },
          ),
        ),
      ]),
    )
  channel.handle_addresses(state) |> expect.to_equal(["watershed/child"])
  channel.routed_handle_addresses(state, "/watershed")
  |> expect.to_equal(Ok(["watershed/child"]))
}

pub fn shared_tree_container_handle_keeps_datastore_identity_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/_C")),
    ])
  handle.resolve_path(marker, "/B")
  |> expect.to_equal(Ok("/A/_C"))
}

pub fn shared_tree_container_absolute_handle_ignores_context_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/_C")),
    ])
  handle.resolve_path(marker, "not-an-absolute-context")
  |> expect.to_equal(Ok("/A/_C"))
}

pub fn shared_tree_container_handle_resolves_relative_channel_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("_C")),
      #("harmless", json.bool(True)),
    ])
  handle.resolve_path(marker, "/A") |> expect.to_equal(Ok("/A/_C"))
}

pub fn shared_tree_container_handle_resolves_from_root_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("A/_C")),
    ])
  handle.resolve_path(marker, "/") |> expect.to_equal(Ok("/A/_C"))
}

pub fn issue45_handle_preserves_legitimate_escaped_components_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A%20B/caf%C3%A9%23%3F%25%2B")),
    ])
  handle.resolve_path(marker, "/context")
  |> expect.to_equal(Ok("/A%20B/caf%C3%A9%23%3F%25%2B"))
  handle.parse_handle(marker)
  |> expect.to_equal(Ok("A%20B/caf%C3%A9%23%3F%25%2B"))
  handle.collect_handle_addresses(marker)
  |> expect.to_equal(["A%20B/caf%C3%A9%23%3F%25%2B"])
}

pub fn issue45_handle_accepts_false_payload_pending_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string(handle.fluid_handle_type)),
      #("url", json.string("/watershed/root")),
      #("payloadPending", json.bool(False)),
    ])
  handle.resolve_path(marker, "/other")
  |> expect.to_equal(Ok("/watershed/root"))
  handle.parse_handle(marker) |> expect.to_equal(Ok("watershed/root"))
  handle.collect_handle_addresses(marker) |> expect.to_equal(["watershed/root"])
  handle.collect_routed_addresses(marker, "/other")
  |> expect.to_equal(Ok(["watershed/root"]))
}

pub fn issue45_handle_rejects_malformed_payload_pending_test() -> Nil {
  [
    json.null(),
    json.string("false"),
    json.int(0),
    json.array([], fn(value) { value }),
    json.object([]),
  ]
  |> list.each(fn(pending) {
    let marker =
      json.object([
        #("type", json.string(handle.fluid_handle_type)),
        #("url", json.string("/watershed/root")),
        #("payloadPending", pending),
      ])
    handle.resolve_path(marker, "/other")
    |> expect.to_equal(Error(handle.InvalidHandle("invalid handle marker")))
    handle.parse_handle(marker) |> expect.to_equal(Error(Nil))
    handle.collect_handle_addresses(marker) |> expect.to_equal([])
    handle.collect_routed_addresses(marker, "/other")
    |> expect.to_equal(Error(handle.InvalidHandle("invalid handle marker")))
  })
}

pub fn issue45_handle_rejects_true_payload_pending_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string(handle.fluid_handle_type)),
      #("url", json.string("/watershed/root")),
      #("payloadPending", json.bool(True)),
    ])
  handle.resolve_path(marker, "/other")
  |> expect.to_equal(Error(handle.UnsupportedHandle("pending handle payload")))
  handle.parse_handle(marker) |> expect.to_equal(Error(Nil))
  handle.collect_handle_addresses(marker) |> expect.to_equal([])
  handle.collect_routed_addresses(marker, "/other")
  |> expect.to_equal(Error(handle.UnsupportedHandle("pending handle payload")))
}

pub fn issue45_handle_rejects_decoded_colon_test() -> Nil {
  ["/A/a:b", "/A/%3A", "/A/a%3ab"]
  |> list.each(assert_invalid_component)
}

pub fn issue45_handle_rejects_decoded_embedded_slash_test() -> Nil {
  ["/A/%2F", "/A/a%2Fb", "/a%2fb/root"]
  |> list.each(assert_invalid_component)
}

fn assert_invalid_component(path: String) -> Nil {
  let marker =
    json.object([
      #("type", json.string(handle.fluid_handle_type)),
      #("url", json.string(path)),
    ])
  handle.resolve_path(marker, "/context")
  |> expect.to_equal(Error(handle.InvalidHandle("invalid path component")))
  handle.encode_path(path)
  |> expect.to_equal(Error(handle.InvalidHandle("invalid path component")))
  handle.reference_from_path(path)
  |> expect.to_equal(Error(handle.InvalidHandle("invalid path component")))
  handle.parse_handle(marker) |> expect.to_equal(Error(Nil))
  handle.collect_handle_addresses(marker) |> expect.to_equal([])
  handle.collect_routed_addresses(marker, "/context")
  |> expect.to_equal(Error(handle.InvalidHandle("invalid path component")))
}

pub fn shared_tree_container_handle_accepts_non_ascii_components_test() -> Nil {
  let marker =
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/資料/árbol")),
    ])
  handle.resolve_path(marker, "/context")
  |> expect.to_equal(Ok("/資料/árbol"))
}

pub fn shared_tree_container_handle_rejects_external_and_traversal_test() -> Nil {
  let values = [
    "https://example.com/A/_C",
    "//example.com/A/_C",
    "../_C",
    "%2e%2e/_C",
    "/A/../_C",
    "/A/%2F/_C",
  ]
  values
  |> list.each(fn(url) {
    handle.resolve_path(
      json.object([
        #("type", json.string("__fluid_handle__")),
        #("url", json.string(url)),
      ]),
      "/A",
    )
    |> expect.to_be_error()
  })
}

pub fn shared_tree_container_handle_rejects_malformed_escape_test() -> Nil {
  let _ =
    handle.resolve_path(
      json.object([
        #("type", json.string("__fluid_handle__")),
        #("url", json.string("/A/%ZZ")),
      ]),
      "/A",
    )
    |> expect.to_be_error()
  Nil
}

pub fn shared_tree_container_handle_rejects_pending_payload_test() -> Nil {
  handle.resolve_path(
    json.object([
      #("type", json.string("__fluid_handle__")),
      #("url", json.string("/A/_C")),
      #("payloadPending", json.bool(True)),
    ]),
    "/A",
  )
  |> expect.to_equal(Error(handle.UnsupportedHandle("pending handle payload")))
}

pub fn shared_tree_container_handle_rejects_wrong_marker_type_test() -> Nil {
  let _ =
    handle.resolve_path(
      json.object([
        #("type", json.string("not-a-handle")),
        #("url", json.string("/A/_C")),
      ]),
      "/A",
    )
    |> expect.to_be_error()
  Nil
}

pub fn shared_tree_container_handle_encodes_absolute_path_test() -> Nil {
  let assert Ok(encoded) = handle.encode_path("/A/_C")
  json.to_string(encoded)
  |> expect.to_equal("{\"type\":\"__fluid_handle__\",\"url\":\"/A/_C\"}")
  let _ = handle.encode_path("A/_C") |> expect.to_be_error()
  Nil
}
