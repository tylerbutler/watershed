//// RichTextOt ↔ channel/wire wiring tests: the OT client-transform
//// kernel driven through `channel` and `wire/op`. Kernel-internal
//// client-transform semantics are covered by `rich_text_ot_kernel_test`/
//// `rich_text_ot_kernel_converge_test`; these pin the *wiring*: channel type
//// dispatch, operation/snapshot wire shape and round trip, malformed-operation
//// rejection, `same_shape`/`same_snapshot`, attach-vs-persisted snapshot
//// semantics, `apply_remote`/`ack_local`/`take_outbound` dispatch, and handle
//// discovery through embeds and attributes.
////
//// These tests drive `rich_text_ot_kernel` directly through `channel` and
//// `wire/op`. Runtime tests cover the public edit API separately.

import watershed/tree/checked_test as checked

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import test_support/expect

import watershed/channel
import watershed/handle
import watershed/json_ot
import watershed/ot_client
import watershed/rich_text_ot
import watershed/rich_text_ot_kernel
import watershed/wire/fluid_container
import watershed/wire/op as wire_op

fn document(raw: String) -> rich_text_ot.Document {
  let assert Ok(document) = rich_text_ot.parse_document(raw)
  document
}

fn delta(raw: String) -> rich_text_ot.Delta {
  let assert Ok(delta) = rich_text_ot.parse_delta(raw)
  delta
}

fn meta(
  sequence_number sequence_number: Int,
  minimum_sequence_number minimum_sequence_number: Int,
  author author: Int,
  self_id self_id: Int,
) -> channel.SequencedMeta {
  channel.SequencedMeta(
    sequence_number: sequence_number,
    last_seen_sequence_number: sequence_number - 1,
    minimum_sequence_number: minimum_sequence_number,
    author: author,
    self: self_id,
    quorum: [author, self_id],
    roster: [author, self_id],
    reference_sequence_number: 0,
    container_index_in_batch: 0,
    transport_author: None,
  )
}

// ── channel type dispatch ────────────────────────────────────────────────────

pub fn issue30_legacy_json_document_with_window_keys_roundtrips_test() -> Nil {
  let legacy =
    json_ot.parse_json(
      "{\"formatVersion\":2,\"document\":[],\"windowFloor\":0,\"headSequenceNumber\":0,\"history\":[]}",
    )
    |> expect.to_be_ok()
  let snapshot = channel.JsonOtSnapshot(legacy)
  let assert fluid_container.ChannelAttach(_, kind, encoded) =
    wire_op.attachment_message("watershed/json", snapshot) |> expect.to_be_ok()
  let decoded =
    wire_op.decode_attach_snapshot(kind, encoded)
    |> expect.to_be_ok()
  decoded |> expect.to_equal(snapshot)
}

pub fn issue30_fix1_rich_history_checks_content_and_scalar_boundaries_test() -> Nil {
  let emoji = document("[{\"insert\":\"\\ud83d\\ude00\"}]")
  list.each(
    [
      ot_client.Window(emoji, 0, 1, [
        ot_client.LogEntry(1, delta("[{\"insert\":\"A\"}]")),
      ]),
      ot_client.Window(document("[{\"insert\":\"B\"}]"), 0, 1, [
        ot_client.LogEntry(1, delta("[{\"insert\":\"A\"}]")),
      ]),
      ot_client.Window(document("[{\"insert\":\"\\ud83d\\ude00A\"}]"), 0, 1, [
        ot_client.LogEntry(1, delta("[{\"retain\":1},{\"insert\":\"A\"}]")),
      ]),
    ],
    fn(window) {
      rich_text_ot_kernel.from_window(window) |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue30_fix1_rich_deletions_and_attribute_history_remain_readable_test() -> Nil {
  let #(state, _) =
    rich_text_ot_kernel.apply_remote(
      rich_text_ot_kernel.new(),
      rich_text_ot_kernel.RichTextOtWireOperation(
        0,
        delta("[{\"insert\":\"\\ud83d\\ude00A\"}]"),
      ),
      1,
      0,
    )
    |> expect.to_be_ok()
  let #(state, _) =
    rich_text_ot_kernel.apply_remote(
      state,
      rich_text_ot_kernel.RichTextOtWireOperation(1, delta("[{\"delete\":2}]")),
      2,
      0,
    )
    |> expect.to_be_ok()
  let #(state, _) =
    rich_text_ot_kernel.apply_remote(
      state,
      rich_text_ot_kernel.RichTextOtWireOperation(
        2,
        delta("[{\"retain\":1,\"attributes\":{\"bold\":true}}]"),
      ),
      3,
      0,
    )
    |> expect.to_be_ok()
  rich_text_ot_kernel.from_window(rich_text_ot_kernel.snapshot(state))
  |> expect.to_equal(Ok(state))
}

pub fn issue30_fix1_v2_ot_attaches_are_rejected_test() -> Nil {
  list.each(issue30_v2_attach_windows(), fn(snapshot) {
    let kind = channel.fluid_type_to_string(channel.snapshot_type(snapshot))
    let encoded =
      json.object([
        #(
          "entries",
          json.preprocessed_array(
            list.map(
              [
                #(".attributes", channel.snapshot_attributes(snapshot)),
                #(
                  "header",
                  channel.encode_snapshot(snapshot) |> expect.to_be_ok(),
                ),
              ],
              fn(blob) {
                json.object([
                  #("path", json.string(blob.0)),
                  #("mode", json.string("100644")),
                  #("type", json.string("Blob")),
                  #(
                    "value",
                    json.object([
                      #("contents", json.string(json.to_string(blob.1))),
                      #("encoding", json.string("utf-8")),
                    ]),
                  ),
                ])
              },
            ),
          ),
        ),
      ])
    wire_op.decode_attach_snapshot(kind, encoded) |> expect.to_be_error()
    Nil
  })
}

pub fn issue30_fix1_v2_ot_attach_writers_refuse_windows_test() -> Nil {
  list.each(issue30_v2_attach_windows(), fn(snapshot) {
    wire_op.attachment_message("watershed/ot", snapshot) |> expect.to_be_error()
    Nil
  })
}

fn issue30_v2_attach_windows() -> List(channel.Snapshot) {
  [
    channel.JsonOtWindowSnapshot(
      ot_client.Window(json_ot.VArray([]), 0, 99, []),
    ),
    channel.RichTextOtWindowSnapshot(
      ot_client.Window(rich_text_ot.empty_document(), 0, 99, []),
    ),
  ]
}

pub fn issue30_rich_history_rejects_impossible_apply_context_test() -> Nil {
  let decoder =
    channel.snapshot_decoder_version(channel.RichTextOtChannel, "2")
    |> expect.to_be_ok()
  let snapshot =
    json.parse(
      "{\"formatVersion\":2,\"document\":[{\"insert\":\"A\"}],\"windowFloor\":0,\"headSequenceNumber\":3,\"history\":[{\"sequenceNumber\":3,\"operation\":[{\"retain\":2},{\"insert\":\"X\"}]}]}",
      decoder,
    )
    |> expect.to_be_ok()
  channel.from_snapshot_at(snapshot, "reader", 3, 0) |> expect.to_be_error()
  Nil
}

pub fn issue30_restoration_validates_history_before_trimming_test() -> Nil {
  let component =
    json_ot.Component(
      ..json_ot.object_insert([json_ot.Key("n")], json_ot.VNull),
      object_insert: None,
      na: Some(json_ot.NInt(0)),
    )
  let snapshot =
    channel.JsonOtWindowSnapshot(
      ot_client.Window(
        json_ot.VObject([#("n", json_ot.VNumber(json_ot.NInt(7)))]),
        0,
        2,
        [ot_client.LogEntry(2, [component])],
      ),
    )
  case channel.from_snapshot_at(snapshot, "replica", 2, 2) {
    Error(channel.UnsupportedOtWindow(_)) -> Nil
    _ -> panic as "unsupported history must not disappear during restoration"
  }
}

pub fn issue30_legacy_and_window_context_boundaries_test() -> Nil {
  list.each(
    [
      channel.JsonOtSnapshot(json_ot.VArray([])),
      channel.RichTextOtSnapshot(rich_text_ot.empty_document()),
    ],
    fn(legacy) {
      let state =
        channel.from_snapshot_at(legacy, "replica", 3, 3)
        |> expect.to_be_ok()
      let snapshot = channel.snapshot_at(state, 4, 3) |> expect.to_be_ok()
      channel.from_snapshot_at(snapshot, "reader", 4, 2) |> expect.to_be_error()
      channel.from_snapshot_at(snapshot, "reader", 5, 3) |> expect.to_be_error()
      Nil
    },
  )
}

pub fn issue30_window_codecs_refuse_malformed_history_test() -> Nil {
  list.each([channel.JsonOtChannel, channel.RichTextOtChannel], fn(kind) {
    let decoder =
      channel.snapshot_decoder_version(kind, "2") |> expect.to_be_ok()
    let doc = "[]"
    list.each(
      [
        "{\"formatVersion\":3,\"document\":"
          <> doc
          <> ",\"windowFloor\":0,\"headSequenceNumber\":3,\"history\":[]}",
        "{\"formatVersion\":2,\"document\":"
          <> doc
          <> ",\"windowFloor\":0,\"headSequenceNumber\":3}",
        "{\"formatVersion\":2,\"document\":"
          <> doc
          <> ",\"windowFloor\":4,\"headSequenceNumber\":3,\"history\":[]}",
        "{\"formatVersion\":2,\"document\":"
          <> doc
          <> ",\"windowFloor\":0,\"headSequenceNumber\":3,\"history\":[{\"sequenceNumber\":3,\"operation\":[]},{\"sequenceNumber\":3,\"operation\":[]}]}",
        "{\"formatVersion\":2,\"document\":"
          <> doc
          <> ",\"windowFloor\":0,\"headSequenceNumber\":3,\"history\":[{\"sequenceNumber\":4,\"operation\":[]}]}",
        "{\"formatVersion\":2,\"document\":"
          <> doc
          <> ",\"windowFloor\":1,\"headSequenceNumber\":3,\"history\":[{\"sequenceNumber\":1,\"operation\":[]}]}",
      ],
      fn(raw) {
        json.parse(raw, decoder) |> expect.to_be_error()
        Nil
      },
    )
  })
}

pub fn rich_text_ot_channel_type_round_trips_test() -> Nil {
  let kind = channel.RichTextOtChannel
  channel.type_to_string(kind) |> expect.to_equal("richTextOt")
  channel.string_to_type("richTextOt") |> expect.to_equal(Ok(kind))
  channel.fluid_type_to_string(kind)
  |> expect.to_equal("org.watershed/richTextOt")
  channel.fluid_string_to_type("org.watershed/richTextOt")
  |> expect.to_equal(Ok(kind))
  channel.string_to_type("richText") |> expect.to_equal(Error(Nil))
  channel.fluid_string_to_type("org.watershed/richText")
  |> expect.to_equal(Error(Nil))
}

pub fn rich_text_ot_init_type_and_new_dispatch_test() -> Nil {
  channel.init_type(channel.InitRichTextOt)
  |> expect.to_equal(channel.RichTextOtChannel)

  let state = channel.new(channel.InitRichTextOt, replica: "client-a")
  channel.channel_type(state) |> expect.to_equal(channel.RichTextOtChannel)
  checked.value(channel.snapshot(state))
  |> expect.to_equal(
    channel.RichTextOtWindowSnapshot(
      ot_client.Window(rich_text_ot.empty_document(), 0, 0, []),
    ),
  )
}

pub fn rich_text_ot_snapshot_type_dispatch_test() -> Nil {
  let snapshot = channel.RichTextOtSnapshot(rich_text_ot.empty_document())
  channel.snapshot_type(snapshot) |> expect.to_equal(channel.RichTextOtChannel)
}

// ── operation wire shape and round trip
// ────────────────────────────────────────────

pub fn rich_text_ot_operation_json_exact_shape_test() -> Nil {
  let operation =
    rich_text_ot_kernel.RichTextOtWireOperation(
      12,
      delta("[{\"insert\":\"hi\"}]"),
    )
  wire_op.encode_rich_text_ot_operation(operation)
  |> json.to_string
  |> expect.to_equal("{\"refSeq\":12,\"delta\":[{\"insert\":\"hi\"}]}")
}

pub fn rich_text_ot_operation_round_trips_through_channel_envelope_test() -> Nil {
  let operation =
    rich_text_ot_kernel.RichTextOtWireOperation(
      3,
      delta(
        "[{\"retain\":2},{\"insert\":\"X\",\"attributes\":{\"bold\":true}}]",
      ),
    )
  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc-1",
      channel.RichTextOtOperation(operation),
    ))
    |> json.to_string
  let assert Ok(dynamic_value) = json.parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc-1", payload)) =
    wire_op.decode_operation_contents(dynamic_value)
  let assert Ok(channel.RichTextOtOperation(decoded)) =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.RichTextOtChannel)),
    )
  decoded |> expect.to_equal(operation)
}

pub fn rich_text_ot_operation_decoder_rejects_non_array_delta_test() -> Nil {
  let assert Ok(dynamic_value) =
    json.parse("{\"refSeq\":0,\"delta\":\"not-an-array\"}", decode.dynamic)
  let _ =
    decode.run(dynamic_value, wire_op.rich_text_ot_operation_decoder())
    |> expect.to_be_error()
  Nil
}

pub fn rich_text_ot_operation_decoder_rejects_malformed_operation_test() -> Nil {
  let assert Ok(dynamic_value) =
    json.parse(
      "{\"refSeq\":0,\"delta\":[{\"insert\":\"x\",\"delete\":1}]}",
      decode.dynamic,
    )
  let _ =
    decode.run(dynamic_value, wire_op.rich_text_ot_operation_decoder())
    |> expect.to_be_error()
  Nil
}

pub fn rich_text_ot_operation_and_snapshot_decoders_reject_null_insert_test() -> Nil {
  let assert Ok(dynamic_value) =
    json.parse("{\"refSeq\":0,\"delta\":[{\"insert\":null}]}", decode.dynamic)
  let _ =
    decode.run(dynamic_value, wire_op.rich_text_ot_operation_decoder())
    |> expect.to_be_error()
  let _ =
    json.parse(
      "[{\"insert\":null}]",
      checked.value(channel.snapshot_decoder(channel.RichTextOtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

pub fn rich_text_ot_wire_strings_remain_text_with_utf16_lengths_test() -> Nil {
  let assert Ok(dynamic_value) =
    json.parse(
      "{\"refSeq\":0,\"delta\":[{\"insert\":\"hello😀\"}]}",
      decode.dynamic,
    )
  let assert Ok(operation) =
    decode.run(dynamic_value, wire_op.rich_text_ot_operation_decoder())
  rich_text_ot.length(operation.delta) |> expect.to_equal(7)
  rich_text_ot.delta_to_operations(operation.delta)
  |> expect.to_equal([
    rich_text_ot.insert_text("hello😀", rich_text_ot.attributes([])),
  ])
  let assert Ok(decoded) =
    json.parse(
      wire_op.encode_rich_text_ot_operation(operation) |> json.to_string,
      wire_op.rich_text_ot_operation_decoder(),
    )
  decoded |> expect.to_equal(operation)
  rich_text_ot.length(decoded.delta) |> expect.to_equal(7)
}

pub fn rich_text_ot_operation_decoder_rejects_missing_reference_sequence_number_test() -> Nil {
  let assert Ok(dynamic_value) =
    json.parse("{\"delta\":[{\"insert\":\"x\"}]}", decode.dynamic)
  let _ =
    decode.run(dynamic_value, wire_op.rich_text_ot_operation_decoder())
    |> expect.to_be_error()
  Nil
}

// ── snapshot wire shape and round trip ──────────────────────────────────────

pub fn rich_text_ot_snapshot_json_exact_shape_test() -> Nil {
  let snapshot =
    channel.RichTextOtSnapshot(document(
      "[{\"insert\":\"hi\",\"attributes\":{\"bold\":true}}]",
    ))
  checked.value(channel.encode_snapshot(snapshot))
  |> json.to_string
  |> expect.to_equal("[{\"insert\":\"hi\",\"attributes\":{\"bold\":true}}]")
}

pub fn rich_text_ot_snapshot_round_trips_test() -> Nil {
  let snapshot = channel.RichTextOtSnapshot(document("[{\"insert\":\"ABC\"}]"))
  let encoded = checked.value(channel.encode_snapshot(snapshot))
  let assert Ok(decoded) =
    json.parse(
      json.to_string(encoded),
      checked.value(channel.snapshot_decoder(channel.RichTextOtChannel)),
    )

  channel.same_snapshot(snapshot, decoded) |> expect.to_be_true()
}

pub fn rich_text_ot_snapshot_decoder_rejects_non_insert_only_operations_test() -> Nil {
  let _ =
    json.parse(
      "[{\"delete\":1}]",
      checked.value(channel.snapshot_decoder(channel.RichTextOtChannel)),
    )
    |> expect.to_be_error()
  Nil
}

// ── attach vs. persisted snapshot ───────────────────────────────────────────

pub fn rich_text_ot_attach_snapshot_includes_pending_persisted_excludes_it_test() -> Nil {
  let kernel = rich_text_ot_kernel.new()
  let a = delta("[{\"insert\":\"A\"}]")
  let assert Ok(#(kernel, _, _)) = rich_text_ot_kernel.submit(kernel, a, 0)
  let state = channel.RichTextOtState(kernel)

  checked.value(channel.snapshot(state))
  |> expect.to_equal(
    channel.RichTextOtWindowSnapshot(
      ot_client.Window(rich_text_ot.empty_document(), 0, 0, []),
    ),
  )
  checked.value(channel.attach_snapshot(state))
  |> expect.to_equal(
    channel.RichTextOtSnapshot(document("[{\"insert\":\"A\"}]")),
  )
}

pub fn rich_text_ot_attach_state_reconstructs_from_snapshot_test() -> Nil {
  let kernel = rich_text_ot_kernel.new()
  let a = delta("[{\"insert\":\"A\"}]")
  let assert Ok(#(kernel, _, _)) = rich_text_ot_kernel.submit(kernel, a, 0)
  let state = channel.RichTextOtState(kernel)

  let assert Ok(attached) = channel.attach_state(state, replica: "client-b")
  let assert channel.RichTextOtState(attached_kernel) = attached
  rich_text_ot_kernel.view(attached_kernel)
  |> expect.to_equal(Ok(document("[{\"insert\":\"A\"}]")))
  rich_text_ot_kernel.summary(attached_kernel)
  |> expect.to_equal(document("[{\"insert\":\"A\"}]"))
}

// ── same_shape / same_snapshot ───────────────────────────────────────────────

pub fn rich_text_ot_same_shape_requires_reference_sequence_number_and_delta_equality_test() -> Nil {
  let operation =
    rich_text_ot_kernel.RichTextOtWireOperation(
      1,
      delta("[{\"insert\":\"A\"}]"),
    )
  let same_operation =
    rich_text_ot_kernel.RichTextOtWireOperation(
      1,
      delta("[{\"insert\":\"A\"}]"),
    )
  channel.same_shape(
    channel.RichTextOtOperation(operation),
    channel.RichTextOtOperation(same_operation),
  )
  |> expect.to_be_true()

  let different_reference_sequence_number =
    rich_text_ot_kernel.RichTextOtWireOperation(
      2,
      delta("[{\"insert\":\"A\"}]"),
    )
  channel.same_shape(
    channel.RichTextOtOperation(operation),
    channel.RichTextOtOperation(different_reference_sequence_number),
  )
  |> expect.to_be_false()

  let different_delta =
    rich_text_ot_kernel.RichTextOtWireOperation(
      1,
      delta("[{\"insert\":\"B\"}]"),
    )
  channel.same_shape(
    channel.RichTextOtOperation(operation),
    channel.RichTextOtOperation(different_delta),
  )
  |> expect.to_be_false()
}

pub fn rich_text_ot_submit_canonicalizes_before_wire_round_trip_test() -> Nil {
  let attributes = rich_text_ot.attributes([])
  let assert Ok(raw) =
    rich_text_ot.delta_retain(rich_text_ot.empty_delta(), 1, attributes)
  let assert Ok(raw) = rich_text_ot.delta_delete(raw, 1)
  let assert Ok(raw) = rich_text_ot.delta_retain(raw, 1, attributes)
  let canonical = delta("[{\"retain\":1},{\"delete\":1}]")
  let kernel =
    rich_text_ot_kernel.from_document(document("[{\"insert\":\"ABC\"}]"))
  let assert Ok(#(kernel, Some(wire_op), _)) =
    rich_text_ot_kernel.submit(kernel, raw, 0)

  ot_client.in_flight(kernel.pending) |> expect.to_equal(Ok(canonical))
  wire_op
  |> expect.to_equal(rich_text_ot_kernel.RichTextOtWireOperation(0, canonical))

  let encoded =
    expect.to_be_ok(wire_op.encode_channel_envelope(
      "watershed/doc-1",
      channel.RichTextOtOperation(wire_op),
    ))
    |> json.to_string
  let assert Ok(dynamic_value) = json.parse(encoded, decode.dynamic)
  let assert Ok(wire_op.ChannelOperation("watershed/doc-1", payload)) =
    wire_op.decode_operation_contents(dynamic_value)
  let assert Ok(decoded) =
    decode.run(
      payload,
      checked.value(wire_op.channel_operation_decoder(channel.RichTextOtChannel)),
    )

  channel.same_shape(channel.RichTextOtOperation(wire_op), decoded)
  |> expect.to_be_true()
}

pub fn rich_text_ot_same_snapshot_requires_canonical_document_equality_test() -> Nil {
  let ours = channel.RichTextOtSnapshot(document("[{\"insert\":\"AB\"}]"))
  let same = channel.RichTextOtSnapshot(document("[{\"insert\":\"AB\"}]"))
  channel.same_snapshot(ours, same) |> expect.to_be_true()

  let different = channel.RichTextOtSnapshot(document("[{\"insert\":\"AC\"}]"))
  channel.same_snapshot(ours, different) |> expect.to_be_false()
}

// ── apply_remote / ack_local / take_outbound dispatch ───────────────────────

pub fn rich_text_ot_apply_remote_dispatch_test() -> Nil {
  let state = channel.RichTextOtState(rich_text_ot_kernel.new())
  let operation =
    channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
      0,
      delta("[{\"insert\":\"X\"}]"),
    ))

  let assert Ok(#(state, events, owed)) =
    channel.apply_remote(
      state,
      operation,
      meta(
        sequence_number: 1,
        minimum_sequence_number: 1,
        author: 0,
        self_id: 1,
      ),
    )
  owed |> expect.to_equal([])
  let assert channel.RichTextOtState(kernel) = state
  rich_text_ot_kernel.summary(kernel)
  |> expect.to_equal(document("[{\"insert\":\"X\"}]"))
  events
  |> expect.to_equal([
    channel.RichTextOtEvent(rich_text_ot_kernel.RichTextOtChanged(
      delta("[{\"insert\":\"X\"}]"),
      False,
    )),
  ])
}

pub fn rich_text_ot_ack_local_dispatch_uses_no_meta_test() -> Nil {
  let kernel = rich_text_ot_kernel.new()
  let a = delta("[{\"insert\":\"A\"}]")
  let assert Ok(#(kernel, Some(wire_op), _)) =
    rich_text_ot_kernel.submit(kernel, a, 0)
  let state = channel.RichTextOtState(kernel)

  let assert Ok(#(state, events, resolution)) =
    channel.ack_local(
      state,
      channel.RichTextOtOperation(wire_op),
      channel.NoMeta,
      meta(
        sequence_number: 1,
        minimum_sequence_number: -1,
        author: 0,
        self_id: 0,
      ),
    )
  events |> expect.to_equal([])
  resolution |> expect.to_equal(None)
  let assert channel.RichTextOtState(kernel) = state
  rich_text_ot_kernel.summary(kernel)
  |> expect.to_equal(document("[{\"insert\":\"A\"}]"))
}

pub fn rich_text_ot_take_outbound_drains_buffered_operation_test() -> Nil {
  let kernel = rich_text_ot_kernel.new()
  let a = delta("[{\"insert\":\"A\"}]")
  let b = delta("[{\"retain\":1},{\"insert\":\"B\"}]")
  let assert Ok(#(kernel, Some(wire_a), _)) =
    rich_text_ot_kernel.submit(kernel, a, 0)
  let assert Ok(#(kernel, _, _)) = rich_text_ot_kernel.submit(kernel, b, 0)
  let state = channel.RichTextOtState(kernel)

  let assert Ok(#(state, _, _)) =
    channel.ack_local(
      state,
      channel.RichTextOtOperation(wire_a),
      channel.NoMeta,
      meta(
        sequence_number: 1,
        minimum_sequence_number: -1,
        author: 0,
        self_id: 0,
      ),
    )

  let #(state, outbound) = channel.take_outbound(state)
  outbound
  |> expect.to_equal(
    Some(
      channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
        1,
        b,
      )),
    ),
  )
  let #(_, again) = channel.take_outbound(state)
  again |> expect.to_equal(None)
}

pub fn rich_text_ot_buffered_emoji_insert_round_trips_after_ack_test() -> Nil {
  let kernel = rich_text_ot_kernel.new()
  let assert Ok(#(kernel, Some(first), _)) =
    rich_text_ot_kernel.submit(kernel, delta("[{\"insert\":\"A\"}]"), 0)
  let assert Ok(#(kernel, None, _)) =
    rich_text_ot_kernel.submit(kernel, delta("[{\"insert\":\"x\"}]"), 0)
  let assert Ok(#(kernel, None, _)) =
    rich_text_ot_kernel.submit(kernel, delta("[{\"insert\":\"😀\"}]"), 0)
  let assert Ok(#(state, _, _)) =
    channel.ack_local(
      channel.RichTextOtState(kernel),
      channel.RichTextOtOperation(first),
      channel.NoMeta,
      meta(
        sequence_number: 1,
        minimum_sequence_number: -1,
        author: 0,
        self_id: 0,
      ),
    )
  let assert #(state, Some(channel.RichTextOtOperation(outbound))) =
    channel.take_outbound(state)
  rich_text_ot.length(outbound.delta) |> expect.to_equal(3)
  outbound.delta |> expect.to_equal(delta("[{\"insert\":\"😀x\"}]"))
  let assert Ok(decoded) =
    json.parse(
      wire_op.encode_rich_text_ot_operation(outbound) |> json.to_string,
      wire_op.rich_text_ot_operation_decoder(),
    )
  decoded |> expect.to_equal(outbound)
  rich_text_ot.length(decoded.delta) |> expect.to_equal(3)
  let assert channel.RichTextOtState(kernel) = state
  rich_text_ot_kernel.view(kernel)
  |> expect.to_equal(Ok(document("[{\"insert\":\"😀xA\"}]")))
}

pub fn rich_text_ot_wrong_channel_type_errors_test() -> Nil {
  let state = channel.new(channel.InitMap, replica: "client-a")
  let operation =
    channel.RichTextOtOperation(rich_text_ot_kernel.RichTextOtWireOperation(
      0,
      delta("[{\"insert\":\"A\"}]"),
    ))
  let _ =
    channel.apply_remote(
      state,
      operation,
      meta(
        sequence_number: 1,
        minimum_sequence_number: -1,
        author: 0,
        self_id: 1,
      ),
    )
    |> expect.to_be_error()
  Nil
}

// ── handle discovery ─────────────────────────────────────────────────────────

fn handle_value(address: String) -> json_ot.JsonValue {
  let assert Ok(value) =
    json_ot.parse_json(json.to_string(handle.encode_handle(address)))
  value
}

pub fn rich_text_ot_discovers_handles_in_embeds_and_attributes_test() -> Nil {
  let assert Ok(document) =
    rich_text_ot.empty_document()
    |> rich_text_ot.document_insert_embed(
      handle_value("embed-child"),
      rich_text_ot.attributes([]),
    )
  let assert Ok(document) =
    document
    |> rich_text_ot.document_insert_text(
      "hi",
      rich_text_ot.attributes([#("link", handle_value("attr-child"))]),
    )
  let kernel = rich_text_ot_kernel.from_document(document)

  channel.handle_addresses(channel.RichTextOtState(kernel))
  |> expect.to_equal(["embed-child", "attr-child"])
}
