//// Focused unit tests for `json_ot_kernel` covering the single-in-flight
//// lifecycle: local submit → ack, remote apply on a fresh document, the
//// concurrent same-index insert that must converge via `side`, and buffer
//// release on ack.

import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import test_support/expect
import watershed/channel
import watershed/json_ot.{type JsonValue, Index, Key, VArray, VObject, VString}
import watershed/json_ot_kernel.{JsonOtWireOperation} as kernel
import watershed/ot_client

fn array(items: List(JsonValue)) -> JsonValue {
  VArray(items)
}

@target(erlang)
@external(erlang, "json_ot_history_work", "measure")
fn measure_history_work(
  size: Int,
  run: fn() -> Result(kernel.JsonOtState, kernel.KernelError),
) -> #(Result(kernel.JsonOtState, kernel.KernelError), Int, Int, Int, Int, Int)

fn wide_window(size: Int) -> ot_client.Window(JsonValue, json_ot.Operation) {
  let sequences =
    list.repeat(Nil, size) |> list.index_map(fn(_, index) { index + 1 })
  let members =
    sequences
    |> list.map(fn(sequence) {
      #(int.to_string(sequence), json_ot.VNumber(json_ot.NInt(sequence)))
    })
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  let history =
    list.map(sequences, fn(sequence) {
      ot_client.LogEntry(sequence, [
        json_ot.object_insert(
          [Key(int.to_string(sequence))],
          json_ot.VNumber(json_ot.NInt(sequence)),
        ),
      ])
    })
  ot_client.Window(VObject(members), 0, size, history)
}

fn permuted_window_fixtures(
  size: Int,
) -> List(ot_client.Window(JsonValue, json_ot.Operation)) {
  let window = wide_window(size)
  let assert VObject(members) = window.document
  let permuted =
    ot_client.Window(
      ..window,
      document: VObject(
        list.reverse(members)
        |> list.map(fn(member) {
          let assert json_ot.VNumber(json_ot.NInt(number)) = member.1
          #(member.0, json_ot.VNumber(json_ot.NFloat(int.to_float(number))))
        }),
      ),
    )
  let encoded =
    channel.encode_snapshot(channel.JsonOtWindowSnapshot(permuted))
    |> expect.to_be_ok()
  let decoder =
    channel.snapshot_decoder_version(channel.JsonOtChannel, "2")
    |> expect.to_be_ok()
  let assert channel.JsonOtWindowSnapshot(decoded) =
    json.parse(json.to_string(encoded), decoder) |> expect.to_be_ok()
  [permuted, decoded]
}

@target(erlang)
fn assert_window_work(
  window: ot_client.Window(JsonValue, json_ot.Operation),
) -> Nil {
  let size = window.head_sequence_number
  let #(restored, paths, masks, preimages, lookups, filters) =
    measure_history_work(size, fn() { kernel.from_window(window) })
  let restored = restored |> expect.to_be_ok()
  restored.sequenced |> expect.to_equal(window.document)
  restored.log |> expect.to_equal(window.history)
  // Count actual validator and linear lookup/filter visits, not elapsed time.
  #(
    paths > 0 && paths <= 16 * size * size,
    masks <= 8 * size + 2048,
    preimages > 0 && preimages <= 16 * size * size,
    lookups > 0 && lookups <= 16 * size * size,
    filters > 0 && filters <= 32 * size * size,
  )
  |> expect.to_equal(#(True, True, True, True, True))
}

@target(erlang)
pub fn issue30_fix3_large_window_work_is_bounded_test() -> Nil {
  list.each([128, 256, 1000], fn(size) { assert_window_work(wide_window(size)) })
}

@target(erlang)
pub fn issue30_fix3_permuted_and_decoded_window_work_is_bounded_test() -> Nil {
  list.each([256, 1000], fn(size) {
    list.each(permuted_window_fixtures(size), assert_window_work)
  })
}

pub fn issue30_fix3_permuted_window_codec_roundtrip_test() -> Nil {
  list.each(permuted_window_fixtures(128), fn(window) {
    let restored = kernel.from_window(window) |> expect.to_be_ok()
    restored.sequenced |> expect.to_equal(window.document)
    restored.log |> expect.to_equal(window.history)
  })
}

pub fn issue30_fix4_duplicate_object_keys_restore_test() -> Nil {
  list.each(
    [
      #(
        VObject([
          #("x", VString("one")),
          #("x", VString("two")),
          #("z", VString("kept")),
        ]),
        [Key("x")],
      ),
      #(
        VObject([
          #(
            "parent",
            VObject([
              #("x", VString("one")),
              #("x", VString("two")),
              #("z", VString("kept")),
            ]),
          ),
        ]),
        [Key("parent"), Key("x")],
      ),
    ],
    fn(example) {
      let first = JsonOtWireOperation(0, [json_ot.object_insert([], example.0)])
      let second =
        JsonOtWireOperation(1, [
          json_ot.object_insert(example.1, VString("new")),
        ])
      let #(source, _) =
        kernel.apply_remote(kernel.from_value(VObject([])), first, 1, 0)
        |> expect.to_be_ok()
      let #(source, _) =
        kernel.apply_remote(source, second, 2, 0) |> expect.to_be_ok()
      let snapshot =
        channel.snapshot_at(channel.JsonOtState(source), 2, 0)
        |> expect.to_be_ok()
      let assert channel.JsonOtState(restored) =
        channel.from_snapshot_at(snapshot, "reader", 2, 0)
        |> expect.to_be_ok()
      restored.sequenced |> expect.to_equal(source.sequenced)
      restored.log |> expect.to_equal(source.log)
    },
  )
  kernel.from_window(
    ot_client.Window(
      VObject([#("x", VObject([#("y", VString("new"))]))]),
      0,
      2,
      [
        ot_client.LogEntry(1, [
          json_ot.object_insert(
            [],
            VObject([
              #("x", VString("invalid first parent")),
              #("x", VObject([#("y", VString("one"))])),
            ]),
          ),
        ]),
        ot_client.LogEntry(2, [
          json_ot.object_insert([Key("x"), Key("y")], VString("new")),
        ]),
      ],
    ),
  )
  |> expect.to_be_error()
  Nil
}

pub fn issue30_fix3_preimages_preserve_order_and_first_match_test() -> Nil {
  let integer = json_ot.VNumber(json_ot.NInt(1))
  let float = json_ot.VNumber(json_ot.NFloat(1.0))
  let other = json_ot.VNumber(json_ot.NFloat(2.0))
  let actual = VObject([#("k", integer), #("k", integer)])
  let expected = VObject([#("k", float), #("k", other)])
  json_ot.apply(actual, [json_ot.object_delete([], expected)])
  |> expect.to_equal(Ok(json_ot.VNull))
  list.each(
    [
      VObject([#("k", other), #("k", float)]),
      VObject([#("k", float)]),
    ],
    fn(preimage) {
      json_ot.apply(actual, [json_ot.object_delete([], preimage)])
      |> expect.to_be_error()
      Nil
    },
  )
  json_ot.apply(VObject([#("a", array([integer])), #("b", VString("kept"))]), [
    json_ot.object_delete(
      [],
      VObject([#("b", VString("kept")), #("a", array([float]))]),
    ),
  ])
  |> expect.to_equal(Ok(json_ot.VNull))
  json_ot.apply(VObject([#("k", integer), #("k", other)]), [
    json_ot.object_delete([], expected),
  ])
  |> expect.to_be_error()
  Nil
}

pub fn issue30_fix3_batch_mask_preserves_partial_ancestors_test() -> Nil {
  list.each(
    [
      #(
        VObject([
          #(
            "outer",
            VObject([
              #("x", VString("old")),
              #("y", VString("known")),
              #("z", VString("old")),
            ]),
          ),
        ]),
        [[Key("outer"), Key("x")], [Key("outer"), Key("z")]],
        VObject([#("outer", VObject([#("y", VString("known"))]))]),
        [
          VObject([]),
          VObject([#("outer", VObject([#("y", VString("wrong"))]))]),
        ],
      ),
      #(
        array([
          VObject([#("x", VString("old")), #("y", VString("first"))]),
          VObject([#("y", VString("second")), #("z", VString("old"))]),
        ]),
        [[Index(0), Key("x")], [Index(1), Key("z")]],
        array([
          VObject([#("y", VString("first"))]),
          VObject([#("y", VString("second"))]),
        ]),
        [
          array([VObject([#("y", VString("first"))])]),
          VString("not an array"),
        ],
      ),
    ],
    fn(fixture) {
      let #(before, paths, valid, invalid) = fixture
      let #(source, _) =
        kernel.apply_remote(
          kernel.new(),
          JsonOtWireOperation(0, [json_ot.object_insert([], before)]),
          1,
          0,
        )
        |> expect.to_be_ok()
      let #(source, _) =
        list.fold(paths, #(source, 1), fn(acc, path) {
          let #(state, sequence) = acc
          let #(state, _) =
            kernel.apply_remote(
              state,
              JsonOtWireOperation(sequence, [
                json_ot.object_insert(path, VString("changed")),
              ]),
              sequence + 1,
              0,
            )
            |> expect.to_be_ok()
          #(state, sequence + 1)
        })
      let window = kernel.snapshot(source)
      let assert [_, ..tail] = window.history
      let candidate = fn(value) {
        ot_client.Window(..window, history: [
          ot_client.LogEntry(1, [json_ot.object_insert([], value)]),
          ..tail
        ])
      }
      let restored = kernel.from_window(candidate(valid)) |> expect.to_be_ok()
      restored.sequenced |> expect.to_equal(source.sequenced)
      list.each(invalid, fn(value) {
        kernel.from_window(candidate(value)) |> expect.to_be_error()
        Nil
      })
    },
  )
}

pub fn issue30_summary_restores_sparse_transform_window_test() -> Nil {
  let a =
    JsonOtWireOperation(0, [json_ot.list_insert([Index(0)], VString("a"))])
  let b =
    JsonOtWireOperation(0, [json_ot.list_insert([Index(0)], VString("b"))])
  let c =
    JsonOtWireOperation(7, [json_ot.list_insert([Index(2)], VString("c"))])
  let #(source, _) =
    kernel.apply_remote(kernel.from_value(array([])), a, 3, 0)
    |> expect.to_be_ok()
  let snapshot =
    channel.snapshot(channel.JsonOtState(source)) |> expect.to_be_ok()
  let assert channel.JsonOtState(restored) =
    channel.from_snapshot(snapshot, replica: "restored") |> expect.to_be_ok()
  let #(source, _) = kernel.apply_remote(source, b, 7, 0) |> expect.to_be_ok()
  let #(restored, _) =
    kernel.apply_remote(restored, b, 7, 0) |> expect.to_be_ok()
  restored.sequenced |> expect.to_equal(array([VString("a"), VString("b")]))
  let #(source, _) = kernel.apply_remote(source, c, 9, 7) |> expect.to_be_ok()
  let #(restored, _) =
    kernel.apply_remote(restored, c, 9, 7) |> expect.to_be_ok()
  restored.sequenced |> expect.to_equal(source.sequenced)
  restored.log |> expect.to_equal([ot_client.LogEntry(9, c.components)])
}

pub fn issue30_fix1_blind_overwrites_preserve_summary_history_test() -> Nil {
  list.each([[Key("x")], []], fn(path) {
    let first =
      JsonOtWireOperation(0, [
        json_ot.object_insert(path, VString("one")),
      ])
    let second =
      JsonOtWireOperation(1, [
        json_ot.object_insert(path, VString("two")),
      ])
    let #(source, _) =
      kernel.apply_remote(kernel.from_value(VObject([])), first, 1, 0)
      |> expect.to_be_ok()
    let #(source, _) =
      kernel.apply_remote(source, second, 2, 0)
      |> expect.to_be_ok()
    let snapshot =
      channel.snapshot_at(channel.JsonOtState(source), 2, 0)
      |> expect.to_be_ok()
    let assert channel.JsonOtState(restored) =
      channel.from_snapshot_at(snapshot, "reader", 2, 0) |> expect.to_be_ok()
    restored.log |> expect.to_equal(source.log)
    let tail =
      JsonOtWireOperation(0, [json_ot.object_insert(path, VString("tail"))])
    let #(source, _) =
      kernel.apply_remote(source, tail, 3, 0) |> expect.to_be_ok()
    let #(restored, _) =
      kernel.apply_remote(restored, tail, 3, 0) |> expect.to_be_ok()
    restored.sequenced |> expect.to_equal(source.sequenced)
  })
  list.each(
    [
      [json_ot.object_insert([], array([VString("one")]))],
      [json_ot.list_insert([Index(0)], VString("one"))],
    ],
    fn(first) {
      list.each([#("one", True), #("wrong", False)], fn(preimage) {
        let restored =
          kernel.from_window(
            ot_client.Window(array([VString("three")]), 0, 3, [
              ot_client.LogEntry(1, first),
              ot_client.LogEntry(2, [
                json_ot.list_replace(
                  [Index(0)],
                  VString(preimage.0),
                  VString("two"),
                ),
              ]),
              ot_client.LogEntry(3, [
                json_ot.object_insert([], array([VString("three")])),
              ]),
            ]),
          )
        case preimage.1 {
          True -> {
            restored |> expect.to_be_ok()
            Nil
          }
          False -> {
            restored |> expect.to_be_error()
            Nil
          }
        }
      })
    },
  )
}

pub fn issue30_fix1_root_replacement_window_checks_postimages_test() -> Nil {
  let operation = [
    json_ot.object_replace([], VString("before"), VString("after")),
  ]
  let #(source, _) =
    kernel.apply_remote(
      kernel.from_value(VString("before")),
      JsonOtWireOperation(0, operation),
      1,
      0,
    )
    |> expect.to_be_ok()
  kernel.from_window(kernel.snapshot(source)) |> expect.to_equal(Ok(source))
  let window = ot_client.Window(VString("wrong"), 0, 1, source.log)
  kernel.from_window(window) |> expect.to_be_error()
  Nil
}

pub fn issue30_fix1_root_preimages_restore_known_history_context_test() -> Nil {
  list.each(
    [
      #([], VString("three")),
      #([Key("x")], VObject([#("x", VString("three"))])),
      #(
        [Key("outer"), Key("x")],
        VObject([#("outer", VObject([#("x", VString("three"))]))]),
      ),
    ],
    fn(fixture) {
      let #(path, document) = fixture
      let first =
        ot_client.LogEntry(1, [json_ot.object_insert(path, VString("one"))])
      let last =
        ot_client.LogEntry(3, [json_ot.object_insert(path, VString("three"))])
      list.each([#("one", True), #("wrong", False)], fn(preimage) {
        let middle =
          ot_client.LogEntry(2, [
            json_ot.object_replace(path, VString(preimage.0), VString("two")),
          ])
        let restored =
          kernel.from_window(
            ot_client.Window(document, 0, 3, [first, middle, last]),
          )
        case preimage.1 {
          True -> {
            restored |> expect.to_be_ok()
            Nil
          }
          False -> {
            restored |> expect.to_be_error()
            Nil
          }
        }
      })
    },
  )
}

pub fn issue30_fix1_deletion_window_checks_postimages_test() -> Nil {
  list.each(
    [
      #([], VString("retained")),
      #([Key("x")], VObject([#("x", VString("retained"))])),
    ],
    fn(fixture) {
      let #(path, document) = fixture
      kernel.from_window(
        ot_client.Window(document, 0, 1, [
          ot_client.LogEntry(1, [json_ot.object_delete(path, VString("before"))]),
        ]),
      )
      |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue30_fix2_semantic_preimages_survive_root_overwrite_test() -> Nil {
  list.each(
    [
      #(json_ot.VNumber(json_ot.NInt(1)), json_ot.VNumber(json_ot.NFloat(1.0))),
      #(
        array([json_ot.VNumber(json_ot.NInt(1))]),
        array([json_ot.VNumber(json_ot.NFloat(1.0))]),
      ),
      #(
        VObject([#("n", json_ot.VNumber(json_ot.NInt(1)))]),
        VObject([#("n", json_ot.VNumber(json_ot.NFloat(1.0)))]),
      ),
    ],
    fn(values) {
      let #(inserted, preimage) = values
      let #(source, _) =
        kernel.apply_remote(
          kernel.from_value(array([])),
          JsonOtWireOperation(0, [json_ot.list_insert([Index(0)], inserted)]),
          1,
          0,
        )
        |> expect.to_be_ok()
      let #(source, _) =
        kernel.apply_remote(
          source,
          JsonOtWireOperation(1, [
            json_ot.list_replace([Index(0)], preimage, VString("replaced")),
          ]),
          2,
          0,
        )
        |> expect.to_be_ok()
      let #(source, _) =
        kernel.apply_remote(
          source,
          JsonOtWireOperation(2, [
            json_ot.object_insert([], VString("final")),
          ]),
          3,
          0,
        )
        |> expect.to_be_ok()
      kernel.from_window(kernel.snapshot(source)) |> expect.to_equal(Ok(source))
    },
  )
  list.each([1.5, 2.0], fn(number) {
    kernel.from_window(
      ot_client.Window(VString("final"), 0, 3, [
        ot_client.LogEntry(1, [
          json_ot.list_insert([Index(0)], json_ot.VNumber(json_ot.NInt(1))),
        ]),
        ot_client.LogEntry(2, [
          json_ot.list_replace(
            [Index(0)],
            json_ot.VNumber(json_ot.NFloat(number)),
            VString("replaced"),
          ),
        ]),
        ot_client.LogEntry(3, [json_ot.object_insert([], VString("final"))]),
      ]),
    )
    |> expect.to_be_error()
    Nil
  })
}

pub fn issue30_fix2_blind_write_preserves_sibling_constraints_test() -> Nil {
  list.each(
    [
      #(
        [Key("y")],
        [Key("x")],
        VObject([#("x", VString("two")), #("y", VString("one"))]),
        VObject([#("x", VString("two")), #("y", VString("wrong"))]),
      ),
      #(
        [Key("outer"), Key("y")],
        [Key("outer"), Key("x")],
        VObject([
          #(
            "outer",
            VObject([
              #("x", VString("two")),
              #("y", VString("one")),
            ]),
          ),
        ]),
        VObject([
          #(
            "outer",
            VObject([
              #("x", VString("two")),
              #("y", VString("wrong")),
            ]),
          ),
        ]),
      ),
      #(
        [Index(0), Key("y")],
        [Index(0), Key("x")],
        array([VObject([#("x", VString("two")), #("y", VString("one"))])]),
        array([VObject([#("x", VString("two")), #("y", VString("wrong"))])]),
      ),
    ],
    fn(fixture) {
      let #(y, x, valid, contradictory) = fixture
      let history = [
        ot_client.LogEntry(1, [json_ot.object_insert(y, VString("one"))]),
        ot_client.LogEntry(2, [json_ot.object_insert(x, VString("two"))]),
      ]
      let restored =
        kernel.from_window(ot_client.Window(valid, 0, 2, history))
        |> expect.to_be_ok()
      restored.log |> expect.to_equal(history)
      kernel.from_window(ot_client.Window(contradictory, 0, 2, history))
      |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue30_fix2_blind_write_preserves_ancestor_constraints_test() -> Nil {
  list.each(
    [
      #(
        VObject([#("x", VString("two"))]),
        [json_ot.object_insert([Key("y")], VString("one"))],
        [Key("x")],
      ),
      #(
        VObject([#("x", VString("two"))]),
        [json_ot.object_insert([], VString("not an object"))],
        [Key("x")],
      ),
      #(
        array([VObject([#("x", VString("two"))])]),
        [
          json_ot.object_insert(
            [],
            array([
              VObject([#("x", VString("old"))]),
              VString("extra item"),
            ]),
          ),
        ],
        [Index(0), Key("x")],
      ),
    ],
    fn(fixture) {
      let #(document, first, path) = fixture
      kernel.from_window(
        ot_client.Window(document, 0, 2, [
          ot_client.LogEntry(1, first),
          ot_client.LogEntry(2, [json_ot.object_insert(path, VString("two"))]),
        ]),
      )
      |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue30_fix2_partial_ancestors_preserve_structural_history_test() -> Nil {
  let before = VObject([#("x", VString("old")), #("y", VString("before"))])
  let a = VObject([#("x", VString("old")), #("y", VString("one"))])
  let b = VObject([#("x", VString("second")), #("y", VString("second"))])
  let c = VObject([#("x", VString("third")), #("y", VString("third"))])
  list.each(
    [
      #(array([before, b]), [
        [json_ot.object_insert([Index(0), Key("y")], VString("one"))],
        [json_ot.list_insert([Index(0)], c)],
        [json_ot.object_insert([Index(1), Key("x")], VString("changed"))],
      ]),
      #(array([before, b]), [
        [json_ot.object_insert([Index(0), Key("y")], VString("one"))],
        [json_ot.list_move([Index(0)], 1)],
        [json_ot.object_insert([Index(1), Key("x")], VString("changed"))],
      ]),
      #(array([c, before, b]), [
        [json_ot.object_insert([Index(1), Key("y")], VString("one"))],
        [json_ot.list_delete([Index(0)], c)],
        [json_ot.object_insert([Index(0), Key("x")], VString("changed"))],
      ]),
      #(VObject([#("outer", before)]), [
        [json_ot.object_insert([Key("outer"), Key("y")], VString("one"))],
        [json_ot.object_replace([Key("outer")], a, b)],
        [json_ot.object_insert([Key("outer"), Key("x")], VString("changed"))],
      ]),
      #(VObject([]), [
        [json_ot.object_insert([Key("y")], VString("one"))],
        [json_ot.object_delete([Key("y")], VString("one"))],
        [json_ot.object_insert([Key("x")], VString("changed"))],
      ]),
    ],
    fn(fixture) {
      let #(initial, operations) = fixture
      let #(source, _) =
        list.fold(
          operations,
          #(kernel.from_value(initial), 0),
          fn(acc, operation) {
            let #(state, sequence) = acc
            let #(state, _) =
              kernel.apply_remote(
                state,
                JsonOtWireOperation(sequence, operation),
                sequence + 1,
                0,
              )
              |> expect.to_be_ok()
            #(state, sequence + 1)
          },
        )
      kernel.from_window(kernel.snapshot(source)) |> expect.to_equal(Ok(source))
    },
  )
}

pub fn issue30_delayed_promotion_sends_rebased_operation_test() -> Nil {
  let a = [json_ot.list_insert([Index(0)], VString("a"))]
  let b = [json_ot.list_insert([Index(1)], VString("b"))]
  let #(state, _, _) =
    kernel.submit(kernel.from_value(array([])), a, 0)
    |> expect.to_be_ok()
  let #(state, _, _) = kernel.submit(state, b, 0) |> expect.to_be_ok()
  let #(state, _) =
    kernel.ack_local(state, JsonOtWireOperation(0, a), 3, 0)
    |> expect.to_be_ok()
  let remote =
    JsonOtWireOperation(3, [json_ot.list_insert([Index(0)], VString("x"))])
  let #(state, _) =
    kernel.apply_remote(state, remote, 7, 7) |> expect.to_be_ok()
  let #(state, sent) = kernel.take_outbound(state)
  sent
  |> expect.to_equal(
    Some(
      JsonOtWireOperation(7, [
        json_ot.list_insert([Index(2)], VString("b")),
      ]),
    ),
  )
  state.log |> expect.to_equal([])
  kernel.view(state)
  |> expect.to_equal(Ok(array([VString("x"), VString("a"), VString("b")])))
}

/// A local edit with nothing in flight is emitted as a wire operation and shows
/// up in the optimistic view immediately; acking it settles `sequenced`.
pub fn local_edit_then_ack_test() -> Nil {
  let state = kernel.from_value(array([]))
  let operation = [json_ot.list_insert([Index(0)], VString("a"))]

  let assert Ok(#(state, sent, _events)) = kernel.submit(state, operation, 0)
  sent |> expect.to_equal(Some(JsonOtWireOperation(0, operation)))
  let assert Ok(view) = kernel.view(state)
  view |> expect.to_equal(array([VString("a")]))
  state.sequenced |> expect.to_equal(array([]))

  let assert Ok(#(state, _events)) =
    kernel.ack_local(state, JsonOtWireOperation(0, operation), 1, 0)
  let #(state, released) = kernel.take_outbound(state)
  released |> expect.to_equal(None)
  state.sequenced |> expect.to_equal(array([VString("a")]))
  ot_client.in_flight(state.pending) |> expect.to_equal(Error(Nil))
}

/// A remote operation on a fresh document applies straight to `sequenced`.
pub fn apply_remote_on_empty_test() -> Nil {
  let state = kernel.from_value(VObject([]))
  let operation = [json_ot.object_insert([Key("x")], VString("y"))]

  let assert Ok(#(state, _events)) =
    kernel.apply_remote(state, JsonOtWireOperation(0, operation), 1, -1)
  state.sequenced |> expect.to_equal(VObject([#("x", VString("y"))]))
}

/// Two clients concurrently insert at list index 0 against the same empty
/// document. `side` comes from the sequence order, so both replicas put the
/// insert that sequenced first in front, and they converge.
pub fn concurrent_same_index_insert_converges_test() -> Nil {
  let document = array([])
  let op0 = [json_ot.list_insert([Index(0)], VString("a"))]
  let op1 = [json_ot.list_insert([Index(0)], VString("b"))]

  let c0 = kernel.from_value(document)
  let assert Ok(#(c0, _, _)) = kernel.submit(c0, op0, 0)
  let assert Ok(#(c0, _)) =
    kernel.ack_local(c0, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c0, _)) =
    kernel.apply_remote(c0, JsonOtWireOperation(0, op1), 2, -1)

  let c1 = kernel.from_value(document)
  let assert Ok(#(c1, _, _)) = kernel.submit(c1, op1, 0)
  let assert Ok(#(c1, _)) =
    kernel.apply_remote(c1, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c1, _)) =
    kernel.ack_local(c1, JsonOtWireOperation(0, op1), 2, -1)

  c0.sequenced |> expect.to_equal(c1.sequenced)
  c0.sequenced |> expect.to_equal(array([VString("a"), VString("b")]))
}

/// Two clients replace the same key against the same base document. The
/// replacement that sequenced first survives at both replicas.
///
/// The tie-break came from the client id of the author before. A reconnect
/// gives a client a new id, so the author of an operation rebased its own
/// pending operation under one id while every other replica transformed that
/// same operation under the new id. The two replicas then gave the pair
/// opposite sides, and the document forked. `side` now comes from the sequence
/// order, which every replica reads in the same way.
pub fn concurrent_same_path_replace_converges_test() -> Nil {
  let document = VObject([#("title", VString("x"))])
  let op0 = [json_ot.object_replace([Key("title")], VString("x"), VString("a"))]
  let op1 = [json_ot.object_replace([Key("title")], VString("x"), VString("b"))]

  let c0 = kernel.from_value(document)
  let assert Ok(#(c0, _, _)) = kernel.submit(c0, op0, 0)
  let assert Ok(#(c0, _)) =
    kernel.ack_local(c0, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c0, _)) =
    kernel.apply_remote(c0, JsonOtWireOperation(0, op1), 2, -1)

  let c1 = kernel.from_value(document)
  let assert Ok(#(c1, _, _)) = kernel.submit(c1, op1, 0)
  let assert Ok(#(c1, _)) =
    kernel.apply_remote(c1, JsonOtWireOperation(0, op0), 1, -1)
  let assert Ok(#(c1, _)) =
    kernel.ack_local(c1, JsonOtWireOperation(0, op1), 2, -1)

  c0.sequenced |> expect.to_equal(c1.sequenced)
  c0.sequenced |> expect.to_equal(VObject([#("title", VString("a"))]))
  kernel.view(c0) |> expect.to_equal(kernel.view(c1))
}

/// A second local edit while one is in flight is buffered (nothing sent), then
/// released as the next wire operation when the first is acked.
pub fn buffer_release_on_ack_test() -> Nil {
  let state = kernel.from_value(array([]))
  let operation_a = [json_ot.list_insert([Index(0)], VString("a"))]
  let operation_b = [json_ot.list_insert([Index(1)], VString("b"))]

  let assert Ok(#(state, sent_a, _)) = kernel.submit(state, operation_a, 0)
  sent_a |> expect.to_equal(Some(JsonOtWireOperation(0, operation_a)))

  let assert Ok(#(state, sent_b, _)) = kernel.submit(state, operation_b, 0)
  sent_b |> expect.to_equal(None)
  ot_client.buffered(state.pending) |> expect.to_equal(Ok(operation_b))

  let assert Ok(#(state, _events)) =
    kernel.ack_local(state, JsonOtWireOperation(0, operation_a), 1, -1)
  let #(state, released) = kernel.take_outbound(state)
  released |> expect.to_equal(Some(JsonOtWireOperation(1, operation_b)))
  ot_client.in_flight(state.pending) |> expect.to_equal(Ok(operation_b))
  ot_client.buffered(state.pending) |> expect.to_equal(Error(Nil))
  state.sequenced |> expect.to_equal(array([VString("a")]))

  let assert Ok(view) = kernel.view(state)
  view |> expect.to_equal(array([VString("a"), VString("b")]))
}

pub fn issue32_remote_events_use_visible_pending_path_test() -> Nil {
  let state = kernel.from_value(array([VString("a"), VString("b")]))
  let #(state, _, _) =
    kernel.submit(
      state,
      [
        json_ot.list_insert([Index(0)], VString("local")),
      ],
      0,
    )
    |> expect.to_be_ok()
  let remote = [json_ot.list_replace([Index(1)], VString("b"), VString("B"))]
  let #(state, events) =
    kernel.apply_remote(state, JsonOtWireOperation(0, remote), 1, 0)
    |> expect.to_be_ok()
  events |> expect.to_equal([kernel.DocumentChanged([Index(2)], False)])
  kernel.view(state)
  |> expect.to_equal(Ok(array([VString("local"), VString("a"), VString("B")])))
  state.sequenced |> expect.to_equal(array([VString("a"), VString("B")]))
}

pub fn issue32_remote_events_include_buffered_path_shift_test() -> Nil {
  let state = kernel.from_value(array([VString("a"), VString("b")]))
  let #(state, _, _) =
    kernel.submit(
      state,
      [
        json_ot.list_insert([Index(0)], VString("first")),
      ],
      0,
    )
    |> expect.to_be_ok()
  let #(state, _, _) =
    kernel.submit(
      state,
      [
        json_ot.list_insert([Index(0)], VString("buffered")),
      ],
      0,
    )
    |> expect.to_be_ok()
  let remote = [json_ot.list_replace([Index(1)], VString("b"), VString("B"))]
  let #(state, events) =
    kernel.apply_remote(state, JsonOtWireOperation(0, remote), 1, 0)
    |> expect.to_be_ok()
  events |> expect.to_equal([kernel.DocumentChanged([Index(3)], False)])
  kernel.view(state)
  |> expect.to_equal(
    Ok(
      array([
        VString("buffered"),
        VString("first"),
        VString("a"),
        VString("B"),
      ]),
    ),
  )
}

pub fn issue32_remote_events_omit_locally_deleted_paths_test() -> Nil {
  let state = kernel.from_value(VObject([#("x", VString("old"))]))
  let #(state, _, _) =
    kernel.submit(state, [json_ot.object_delete([Key("x")], VString("old"))], 0)
    |> expect.to_be_ok()
  let remote = [
    json_ot.subtype_component(
      [Key("x")],
      "text0",
      VArray([
        VObject([
          #("i", VString("new")),
          #("p", json_ot.VNumber(json_ot.NInt(0))),
        ]),
      ]),
    ),
  ]
  let #(state, events) =
    kernel.apply_remote(state, JsonOtWireOperation(0, remote), 1, 0)
    |> expect.to_be_ok()
  events |> expect.to_equal([])
  kernel.view(state) |> expect.to_equal(Ok(VObject([])))
}

pub fn issue32_rejects_unsupported_retained_history_before_gc_test() -> Nil {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([], json_ot.VNumber(json_ot.NInt(0))),
      object_insert: None,
      na: Some(json_ot.NInt(0)),
    )
  let state =
    kernel.JsonOtState(..kernel.from_value(VObject([])), log: [
      ot_client.LogEntry(1, [component]),
    ])
  kernel.apply_remote(state, JsonOtWireOperation(1, []), 2, 2)
  |> expect.to_equal(Error(kernel.UnsupportedHistory("na")))
  state.log |> expect.to_equal([ot_client.LogEntry(1, [component])])
}

pub fn issue32_fix1_concurrent_numeric_replacements_follow_either_sequence_order_test() -> Nil {
  list.each([#(3, 4), #(4, 3)], fn(order) {
    let #(first, second) = order
    let initial = VObject([#("n", json_ot.VNumber(json_ot.NInt(0)))])
    let operation_a = [
      json_ot.object_replace(
        [Key("n")],
        json_ot.VNumber(json_ot.NInt(0)),
        json_ot.VNumber(json_ot.NInt(first)),
      ),
    ]
    let operation_b = [
      json_ot.object_replace(
        [Key("n")],
        json_ot.VNumber(json_ot.NInt(0)),
        json_ot.VNumber(json_ot.NInt(second)),
      ),
    ]
    let assert #(a, Some(sent_a), _) =
      kernel.submit(kernel.from_value(initial), operation_a, 0)
      |> expect.to_be_ok()
    let assert #(b, Some(sent_b), _) =
      kernel.submit(kernel.from_value(initial), operation_b, 0)
      |> expect.to_be_ok()
    sent_a.reference_sequence_number |> expect.to_equal(0)
    sent_b.reference_sequence_number |> expect.to_equal(0)
    let #(a, _) = kernel.ack_local(a, sent_a, 1, 0) |> expect.to_be_ok()
    let #(b, _) = kernel.apply_remote(b, sent_a, 1, 0) |> expect.to_be_ok()
    let #(a, _) = kernel.apply_remote(a, sent_b, 2, 0) |> expect.to_be_ok()
    let #(b, _) = kernel.ack_local(b, sent_b, 2, 0) |> expect.to_be_ok()
    let expected = Ok(VObject([#("n", json_ot.VNumber(json_ot.NInt(first)))]))
    kernel.view(a) |> expect.to_equal(expected)
    kernel.view(b) |> expect.to_equal(expected)
  })
}
