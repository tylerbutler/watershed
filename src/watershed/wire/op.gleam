//// DDS codecs inside routed Fluid container envelopes.
////
//// Channel operations carry no type. The runtime selects the payload decoder
//// from its checked registry. Attach messages carry channel attributes and
//// snapshot blobs. The SharedMap codec uses upstream Plain values. Other
//// existing DDSes retain their native payloads and Watershed type identifiers.
////
//// A summarize operation announces a stored document summary.
//// Tree documents use the declared Fluid summary hierarchy.
//// Other existing DDSes retain their native summary payloads.

import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

import lattice_core/replica_id
import lattice_core/version_vector
import lattice_counters/g_counter
import lattice_counters/pn_counter
import lattice_maps/crdt
import lattice_maps/lww_map
import lattice_maps/or_map
import lattice_registers/lww_register
import lattice_registers/mv_register
import lattice_sequence/sequence
import lattice_sets/g_set
import lattice_sets/or_set
import lattice_sets/two_p_set
import lattice_text/text
import watershed/channel
import watershed/claims_kernel.{type ClaimOperation, Claim}
import watershed/counter_kernel.{type CounterOperation, Increment}
import watershed/directory_kernel.{type DirectoryOperation}
import watershed/fifo_work_queue_kernel.{type FifoWorkQueueOperation}
import watershed/fluid_ids
import watershed/g_counter_kernel.{type GCounterOperation}
import watershed/g_set_kernel.{type GSetOperation}
import watershed/handle
import watershed/json_ot
import watershed/json_ot_kernel.{type JsonOtWireOperation, JsonOtWireOperation}
import watershed/lww_map_kernel.{type LwwMapOperation}
import watershed/lww_register_kernel.{type LwwRegisterOperation}
import watershed/map_kernel.{type MapOperation, Clear, Delete, Set}
import watershed/mv_register_kernel.{type MvRegisterOperation}
import watershed/or_map_kernel.{type OrMapOperation}
import watershed/or_map_set_leaf
import watershed/or_set_kernel.{type OrSetOperation}
import watershed/pact_map_kernel
import watershed/pn_counter_kernel.{type PnCounterOperation}
import watershed/register_map_kernel.{type WriteOperation, Write}
import watershed/rich_text_ot
import watershed/rich_text_ot_kernel.{
  type RichTextOtWireOperation, RichTextOtWireOperation,
}
import watershed/sequence_crdt_kernel.{type SequenceCrdtOperation}
import watershed/task_manager_kernel.{type TaskManagerOperation}
import watershed/text_crdt_kernel.{type TextCrdtOperation}
import watershed/tree/codec
import watershed/tree/codec/summary as tree_summary_codec
import watershed/tree/summary as tree_summary
import watershed/tree_kernel
import watershed/two_p_set_kernel.{type TwoPSetOperation}
import watershed/wire.{type OutboundOperation}
import watershed/wire/fluid_container
import watershed/wire/fluid_summary
import watershed/wire/json_object
import watershed/wire/socket

/// The contents of a sequenced `"op"` message. The contents are a kernel
/// channel operation, whose payload is not decoded yet because the
/// address-to-channel-type lookup must run first. Or the contents are an attach
/// envelope, which carries a channel snapshot.
pub type OperationContents {
  ChannelOperation(address: String, contents: Dynamic)
  AttachOperation(address: String, snapshot: channel.Snapshot)
}

/// Wrap a kernel operation in the document envelope as an outbound `"op"`
/// message.
pub fn outbound_channel_operation(
  address address: String,
  client_sequence_number client_sequence_number: Int,
  reference_sequence_number reference_sequence_number: Int,
  operation operation: channel.ChannelOperation,
) -> Result(OutboundOperation, fluid_container.ContainerError) {
  use contents <- result.try(encode_channel_envelope(address, operation))
  Ok(wire.OutboundOperation(
    client_sequence_number: client_sequence_number,
    reference_sequence_number: reference_sequence_number,
    operation_type: "op",
    contents: contents,
    metadata: None,
  ))
}

/// Encode a routed channel attach with attributes and a header blob.
pub fn encode_attach(
  address: String,
  snapshot: channel.Snapshot,
) -> Result(Json, fluid_container.ContainerError) {
  use message <- result.try(attachment_message(address, snapshot))
  fluid_container.encode(message)
}

pub fn attachment_message(
  address: String,
  snapshot: channel.Snapshot,
) -> Result(fluid_container.MessageKind, fluid_container.ContainerError) {
  use route <- result.try(fluid_container.route_from_path("/" <> address))
  let kind = channel.snapshot_type(snapshot)
  use snapshot <- result.try(channel_attach_snapshot(
    snapshot,
    Some("/" <> fluid_summary.encode_component(route.data_store_id)),
  ))
  Ok(fluid_container.ChannelAttach(
    route,
    channel.fluid_type_to_string(kind),
    snapshot,
  ))
}

pub fn encode_tree_attach(
  route: fluid_container.Route,
  snapshot: tree_kernel.TreeSnapshot,
  compressor: fluid_ids.Compressor,
) -> Result(fluid_container.MessageKind, fluid_container.ContainerError) {
  use snapshot <- result.try(tree_attach_snapshot(snapshot, compressor))
  Ok(fluid_container.ChannelAttach(
    route,
    channel.fluid_type_to_string(channel.TreeChannel),
    snapshot,
  ))
}

fn tree_attach_snapshot(
  snapshot: tree_kernel.TreeSnapshot,
  compressor: fluid_ids.Compressor,
) -> Result(Json, fluid_container.ContainerError) {
  use wire <- result.try(
    tree_summary.to_wire(snapshot)
    |> result.map_error(fn(error) {
      fluid_container.MalformedMessage("tree attach", string.inspect(error))
    }),
  )
  use summary <- result.try(
    tree_summary_codec.encode(
      wire,
      fluid_ids.local_session(compressor),
      codec.EncodeContext(codec.Fluid310, compressor, Some(wire.schema)),
    )
    |> result.map_error(fn(error) {
      fluid_container.MalformedMessage("tree attach", string.inspect(error))
    }),
  )
  use entries <- result.try(case summary {
    fluid_summary.SummaryTree(entries) ->
      list.try_map(entries, fn(entry) { attach_summary_entry(entry.0, entry.1) })
    _ ->
      Error(fluid_container.MalformedMessage(
        "tree attach",
        "tree summary root is not a tree",
      ))
  })
  let attributes = channel.fluid_attributes(channel.TreeChannel)
  let gc =
    json.object([
      #("gcNodes", json.object([#("/", json.array([], json.string))])),
    ])
  Ok(
    json.object([
      #(
        "entries",
        json.preprocessed_array(
          list.append(entries, [
            attach_blob(".attributes", attributes),
            attach_blob(".gcdata", gc),
          ]),
        ),
      ),
    ]),
  )
}

fn attach_summary_entry(
  path: String,
  entry: fluid_summary.SummaryEntry,
) -> Result(Json, fluid_container.ContainerError) {
  case entry {
    fluid_summary.SummaryBlob(bytes) -> {
      use contents <- result.try(
        bit_array.to_string(bytes)
        |> result.map_error(fn(_) {
          fluid_container.MalformedMessage(
            "tree attach",
            "summary blob is not UTF-8",
          )
        }),
      )
      Ok(
        json.object([
          #("path", json.string(path)),
          #("mode", json.string("100644")),
          #("type", json.string("Blob")),
          #(
            "value",
            json.object([
              #("contents", json.string(contents)),
              #("encoding", json.string("utf-8")),
            ]),
          ),
        ]),
      )
    }
    fluid_summary.SummaryTree(entries) -> {
      use entries <- result.try(
        list.try_map(entries, fn(entry) {
          attach_summary_entry(entry.0, entry.1)
        }),
      )
      Ok(attach_tree_entry(
        path,
        json.object([#("entries", json.preprocessed_array(entries))]),
      ))
    }
    fluid_summary.SummaryHandle(..) ->
      Error(fluid_container.UnsupportedMessage(
        "tree attach summary handles are not supported",
      ))
  }
}

pub fn encode_datastore_attach(
  data_store_id: String,
  package_path: List(String),
  channels: List(#(String, channel.Snapshot)),
  routes: List(String),
) -> Result(fluid_container.MessageKind, fluid_container.ContainerError) {
  encode_datastore_attach_context(
    data_store_id,
    package_path,
    channels,
    routes,
    None,
  )
}

pub fn encode_datastore_attach_with_context(
  data_store_id: String,
  package_path: List(String),
  channels: List(#(String, channel.Snapshot)),
  routes: List(String),
  compressor: fluid_ids.Compressor,
) -> Result(fluid_container.MessageKind, fluid_container.ContainerError) {
  encode_datastore_attach_context(
    data_store_id,
    package_path,
    channels,
    routes,
    Some(compressor),
  )
}

fn encode_datastore_attach_context(
  data_store_id: String,
  package_path: List(String),
  channels: List(#(String, channel.Snapshot)),
  routes: List(String),
  compressor: Option(fluid_ids.Compressor),
) -> Result(fluid_container.MessageKind, fluid_container.ContainerError) {
  use _ <- result.try(case package_path {
    ["org.watershed.shared-tree.m7.graph"] -> Ok(Nil)
    _ ->
      Error(fluid_container.UnsupportedMessage(
        "unsupported declared datastore package",
      ))
  })
  use store_type <- result.try(
    list.last(package_path)
    |> result.map_error(fn(_) {
      fluid_container.MalformedMessage(
        "datastore attach",
        "missing package identity",
      )
    }),
  )
  use channel_entries <- result.try(
    list.try_map(channels, fn(entry) {
      use snapshot <- result.try(case entry.1, compressor {
        channel.TreeSnapshot(snapshot), Some(compressor) ->
          tree_attach_snapshot(snapshot, compressor)
        channel.TreeSnapshot(_), None ->
          Error(fluid_container.UnsupportedMessage(
            "tree attach requires document context",
          ))
        snapshot, _ -> channel_attach_snapshot(snapshot, None)
      })
      Ok(attach_tree_entry(entry.0, snapshot))
    }),
  )
  let component =
    json.object([
      #(
        "pkg",
        json.string(json.to_string(json.array(package_path, json.string))),
      ),
      #("summaryFormatVersion", json.int(2)),
      #("isRootDataStore", json.bool(False)),
    ])
  let gc =
    json.object([
      #(
        "gcNodes",
        json.object([
          #(
            "/root",
            json.array(list.append(routes, ["/" <> data_store_id]), json.string),
          ),
          #("/", json.array(["/" <> data_store_id <> "/root"], json.string)),
        ]),
      ),
    ])
  let contents =
    json.object([
      #("id", json.string(data_store_id)),
      #(
        "snapshot",
        json.object([
          #(
            "entries",
            json.preprocessed_array([
              attach_tree_entry(
                ".channels",
                json.object([
                  #("entries", json.preprocessed_array(channel_entries)),
                ]),
              ),
              attach_blob(".component", component),
              attach_blob(".gcdata", gc),
            ]),
          ),
        ]),
      ),
      #("type", json.string(store_type)),
    ])
  use _ <- result.try(
    fluid_container.encode(fluid_container.DatastoreAttach(
      data_store_id,
      contents,
    )),
  )
  Ok(fluid_container.DatastoreAttach(data_store_id, contents))
}

fn channel_attach_snapshot(
  snapshot: channel.Snapshot,
  source_context: Option(String),
) -> Result(Json, fluid_container.ContainerError) {
  use _ <- result.try(case snapshot {
    channel.JsonOtWindowSnapshot(_) | channel.RichTextOtWindowSnapshot(_) ->
      Error(fluid_container.UnsupportedMessage(
        "version 2 OT windows are summary-only",
      ))
    _ -> Ok(Nil)
  })
  let attributes = channel.snapshot_attributes(snapshot)
  use blobs <- result.try(case snapshot {
    channel.MapSnapshot(entries) -> Ok(encode_map_attach_blobs(entries))
    _ ->
      channel.encode_snapshot(snapshot)
      |> result.map(fn(encoded) { [attach_blob("header", encoded)] })
      |> result.map_error(fn(error) {
        fluid_container.MalformedMessage("attach", string.inspect(error))
      })
  })
  use gc <- result.try(case snapshot, source_context {
    channel.MapSnapshot(entries), Some(context) -> {
      use addresses <- result.try(
        entries
        |> list.try_map(fn(entry) {
          handle.collect_routed_addresses(entry.1, context)
          |> result.map_error(fn(error) {
            fluid_container.InvalidRoute(
              "SharedMap attach GC",
              string.inspect(error),
            )
          })
        }),
      )
      let routes =
        list.flatten(addresses)
        |> list.unique
        |> list.map(fn(address) { "/" <> address })
      Ok([
        attach_blob(
          ".gcdata",
          json.object([
            #("gcNodes", json.object([#("/", json.array(routes, json.string))])),
          ]),
        ),
      ])
    }
    _, _ -> Ok([])
  })
  Ok(
    json.object([
      #(
        "entries",
        json.preprocessed_array(list.append(
          list.append(blobs, [attach_blob(".attributes", attributes)]),
          gc,
        )),
      ),
    ]),
  )
}

fn attach_blob(path: String, contents: Json) -> Json {
  json.object([
    #("path", json.string(path)),
    #("mode", json.string("100644")),
    #("type", json.string("Blob")),
    #(
      "value",
      json.object([
        #("contents", json.string(json.to_string(contents))),
        #("encoding", json.string("utf-8")),
      ]),
    ),
  ])
}

fn attach_tree_entry(path: String, contents: Json) -> Json {
  json.object([
    #("path", json.string(path)),
    #("mode", json.string("040000")),
    #("type", json.string("Tree")),
    #("value", contents),
  ])
}

pub fn outbound_attach_operation(
  address address: String,
  client_sequence_number client_sequence_number: Int,
  reference_sequence_number reference_sequence_number: Int,
  snapshot snapshot: channel.Snapshot,
) -> Result(OutboundOperation, fluid_container.ContainerError) {
  use contents <- result.try(encode_attach(address, snapshot))
  Ok(wire.OutboundOperation(
    client_sequence_number: client_sequence_number,
    reference_sequence_number: reference_sequence_number,
    operation_type: "op",
    contents: contents,
    metadata: None,
  ))
}

/// A `"summarize"` operation that announces a stored snapshot. The contents
/// carry the fields that the server needs. `handle` is the staged tree SHA.
/// `head` is the current published commit SHA, or an empty string for the first
/// summary. `parents` is empty for the first summary and otherwise contains
/// only `head`.
pub fn outbound_summarize_operation(
  client_sequence_number client_sequence_number: Int,
  reference_sequence_number reference_sequence_number: Int,
  handle handle: String,
  message message: String,
  parents parents: List(String),
  head head: String,
) -> OutboundOperation {
  wire.OutboundOperation(
    client_sequence_number: client_sequence_number,
    reference_sequence_number: reference_sequence_number,
    operation_type: "summarize",
    contents: json.object([
      #("handle", json.string(handle)),
      #("message", json.string(message)),
      #("parents", json.array(parents, json.string)),
      #("head", json.string(head)),
    ]),
    metadata: None,
  )
}

/// The routed Fluid container envelope around a kernel operation.
pub fn encode_channel_envelope(
  address: String,
  operation: channel.ChannelOperation,
) -> Result(Json, fluid_container.ContainerError) {
  use route <- result.try(fluid_container.route_from_path("/" <> address))
  use contents <- result.try(
    encode_channel_operation(operation)
    |> result.map_error(fn(error) {
      fluid_container.MalformedMessage("channel", string.inspect(error))
    }),
  )
  fluid_container.encode(fluid_container.ChannelOperation(route, contents))
}

pub fn encode_channel_operation(
  operation: channel.ChannelOperation,
) -> Result(Json, channel.ChannelError) {
  case operation {
    channel.TreeOperation(_) ->
      Error(channel.MissingDocumentContext(
        "tree operation requires document context",
      ))
    channel.MapOperation(operation) -> Ok(encode_map_operation(operation))
    channel.CounterOperation(operation) ->
      Ok(encode_counter_operation(operation))
    channel.PnCounterOperation(operation) ->
      Ok(encode_pn_counter_operation(operation))
    channel.GCounterOperation(operation) ->
      Ok(encode_g_counter_operation(operation))
    channel.MvRegisterOperation(operation) ->
      Ok(encode_mv_register_operation(operation))
    channel.LwwRegisterOperation(operation) ->
      Ok(encode_lww_register_operation(operation))
    channel.LwwMapOperation(operation) ->
      Ok(encode_lww_map_operation(operation))
    channel.OrMapOperation(operation) -> Ok(encode_or_map_operation(operation))
    channel.OrSetOperation(operation) -> Ok(encode_or_set_operation(operation))
    channel.GSetOperation(operation) -> Ok(encode_g_set_operation(operation))
    channel.TwoPSetOperation(operation) ->
      Ok(encode_two_p_set_operation(operation))
    channel.RegisterMapOperation(operation) ->
      Ok(encode_register_map_operation(operation))
    channel.ClaimsOperation(operation) -> Ok(encode_claim_operation(operation))
    channel.TaskManagerOperation(operation) ->
      Ok(encode_task_manager_operation(operation))
    channel.JsonOtOperation(operation) ->
      Ok(encode_json_ot_operation(operation))
    channel.DirectoryOperation(operation, message_id) ->
      Ok(encode_directory_operation(operation, message_id))
    channel.PactMapOperation(operation) ->
      Ok(encode_pact_map_operation(operation))
    channel.FifoWorkQueueOperation(operation) ->
      Ok(encode_fifo_work_queue_operation(operation))
    channel.SequenceCrdtOperation(operation) ->
      Ok(encode_sequence_crdt_operation(operation))
    channel.RichTextOtOperation(operation) ->
      Ok(encode_rich_text_ot_operation(operation))
    channel.TextCrdtOperation(operation) ->
      Ok(encode_text_crdt_operation(operation))
  }
}

/// The decoder for the `contents` payload of a channel operation. The
/// registered type of the channel selects it. This is stage two of
/// `decode_operation_contents`.
pub fn channel_operation_decoder(
  channel_type: channel.ChannelType,
) -> Result(Decoder(channel.ChannelOperation), channel.ChannelError) {
  case channel_type {
    channel.TreeChannel ->
      Error(channel.MissingDocumentContext(
        "tree operation requires document context",
      ))
    channel.MapChannel ->
      Ok(map_operation_decoder() |> decode.map(channel.MapOperation))
    channel.CounterChannel ->
      Ok(counter_operation_decoder() |> decode.map(channel.CounterOperation))
    channel.PnCounterChannel ->
      Ok(
        pn_counter_operation_decoder() |> decode.map(channel.PnCounterOperation),
      )
    channel.GCounterChannel ->
      Ok(g_counter_operation_decoder() |> decode.map(channel.GCounterOperation))
    channel.MvRegisterChannel ->
      Ok(
        mv_register_operation_decoder()
        |> decode.map(channel.MvRegisterOperation),
      )
    channel.LwwRegisterChannel ->
      Ok(
        lww_register_operation_decoder()
        |> decode.map(channel.LwwRegisterOperation),
      )
    channel.LwwMapChannel ->
      Ok(
        lww_map_operation_decoder()
        |> decode.map(channel.LwwMapOperation),
      )
    channel.OrMapChannel ->
      Ok(or_map_operation_decoder() |> decode.map(channel.OrMapOperation))
    channel.OrSetChannel ->
      Ok(or_set_operation_decoder() |> decode.map(channel.OrSetOperation))
    channel.GSetChannel ->
      Ok(g_set_operation_decoder() |> decode.map(channel.GSetOperation))
    channel.TwoPSetChannel ->
      Ok(two_p_set_operation_decoder() |> decode.map(channel.TwoPSetOperation))
    channel.RegisterMapChannel ->
      Ok(
        register_map_operation_decoder()
        |> decode.map(channel.RegisterMapOperation),
      )
    channel.ClaimsChannel ->
      Ok(claim_operation_decoder() |> decode.map(channel.ClaimsOperation))
    channel.TaskManagerChannel ->
      Ok(
        task_manager_operation_decoder()
        |> decode.map(channel.TaskManagerOperation),
      )
    channel.JsonOtChannel ->
      Ok(json_ot_operation_decoder() |> decode.map(channel.JsonOtOperation))
    channel.DirectoryChannel -> Ok(directory_operation_decoder())
    channel.PactMapChannel ->
      Ok(pact_map_operation_decoder() |> decode.map(channel.PactMapOperation))
    channel.FifoWorkQueueChannel ->
      Ok(
        fifo_work_queue_operation_decoder()
        |> decode.map(channel.FifoWorkQueueOperation),
      )
    channel.SequenceCrdtChannel ->
      Ok(
        sequence_crdt_operation_decoder()
        |> decode.map(channel.SequenceCrdtOperation),
      )
    channel.RichTextOtChannel ->
      Ok(
        rich_text_ot_operation_decoder()
        |> decode.map(channel.RichTextOtOperation),
      )
    channel.TextCrdtChannel ->
      Ok(text_crdt_operation_decoder() |> decode.map(channel.TextCrdtOperation))
  }
}

/// The routed Fluid container envelope around a map operation.
pub fn encode_map_envelope(
  address: String,
  operation: MapOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.MapOperation(operation))
}

pub fn encode_map_operation(operation: MapOperation) -> Json {
  case operation {
    Set(key, value) ->
      json.object([
        #("type", json.string("set")),
        #("key", json.string(key)),
        #(
          "value",
          json.object([
            #("type", json.string("Plain")),
            #("value", value),
          ]),
        ),
      ])
    Delete(key) ->
      json.object([
        #("type", json.string("delete")),
        #("key", json.string(key)),
      ])
    Clear -> json.object([#("type", json.string("clear"))])
  }
}

pub fn decode_map_header(
  header: Json,
) -> Result(List(#(String, Json)), String) {
  decode_map_header_string(json.to_string(header))
}

pub fn decode_map_header_string(
  raw: String,
) -> Result(List(#(String, Json)), String) {
  decode_map_snapshot(raw, [])
}

pub fn decode_map_snapshot(
  raw: String,
  blobs: List(#(String, String)),
) -> Result(List(#(String, Json)), String) {
  use #(names, inline) <- result.try(decode_map_header_parts(raw))
  use _ <- result.try(
    case
      list.sort(names, string.compare)
      == list.sort(list.map(blobs, fn(blob) { blob.0 }), string.compare)
    {
      True -> Ok(Nil)
      False if names != [] && blobs == [] ->
        Error("SharedMap header requires external blobs")
      False -> Error("SharedMap header references missing or extra blobs")
    },
  )
  use entries <- result.try(
    list.try_fold(names, inline, fn(entries, name) {
      use raw <- result.try(
        list.key_find(blobs, name)
        |> result.replace_error("SharedMap header requires external blobs"),
      )
      use more <- result.try(decode_map_content(raw))
      Ok(list.append(entries, more))
    }),
  )
  case list.length(entries) == dict.size(dict.from_list(entries)) {
    True -> Ok(entries)
    False -> Error("duplicate SharedMap key across snapshot blobs")
  }
}

fn decode_map_header_parts(
  raw: String,
) -> Result(#(List(String), List(#(String, Json))), String) {
  use blobs <- result.try(
    json.parse(raw, map_header_decoder())
    |> result.map_error(fn(error) {
      "invalid SharedMap header: " <> string.inspect(error)
    }),
  )
  use fields <- result.try(json_object.members(raw))
  use content <- result.try(
    list.key_find(fields, "content")
    |> result.replace_error("missing SharedMap content"),
  )
  use entries <- result.try(decode_map_content(content))
  Ok(#(blobs, entries))
}

fn decode_map_content(raw: String) -> Result(List(#(String, Json)), String) {
  use entries <- result.try(json_object.members(raw))
  list.try_map(entries, fn(entry) {
    use value <- result.try(
      json.parse(entry.1, plain_value_decoder())
      |> result.map_error(fn(_) { "invalid SharedMap value" }),
    )
    Ok(#(entry.0, value))
  })
}

fn encode_map_attach_blobs(entries: List(#(String, Json))) -> List(Json) {
  encode_map_snapshot(entries)
  |> list.map(fn(blob) { attach_blob(blob.0, blob.1) })
}

/// Encode map entries as named Fluid blobs without changes to key order.
pub fn encode_map_snapshot(
  entries: List(#(String, Json)),
) -> List(#(String, Json)) {
  let keys = fn(entries: List(#(String, Json))) {
    list.map(entries, fn(entry) { entry.0 })
  }
  case keys(json_object.javascript_order(entries)) == keys(entries) {
    True -> [#("header", encode_map_header(entries))]
    False -> {
      // Separate blobs preserve map order when object keys would reorder it.
      let blobs =
        list.index_map(entries, fn(entry, index) {
          #("blob" <> int.to_string(index), entry)
        })
      [
        #(
          "header",
          json.object([
            #("blobs", json.array(blobs, fn(blob) { json.string(blob.0) })),
            #("content", json.object([])),
          ]),
        ),
        ..list.map(blobs, fn(blob) { #(blob.0, encode_map_content([blob.1])) })
      ]
    }
  }
}

pub fn encode_map_header(entries: List(#(String, Json))) -> Json {
  json.object([
    #("blobs", json.preprocessed_array([])),
    #("content", encode_map_content(entries)),
  ])
}

fn encode_map_content(entries: List(#(String, Json))) -> Json {
  json.object(
    list.map(entries, fn(entry) {
      #(
        entry.0,
        json.object([
          #("type", json.string("Plain")),
          #("value", entry.1),
        ]),
      )
    }),
  )
}

fn map_header_decoder() -> Decoder(List(String)) {
  use blobs <- decode.field("blobs", decode.list(decode.string))
  use _content <- decode.field(
    "content",
    decode.dict(decode.string, plain_value_decoder()),
  )
  decode.success(blobs)
}

/// The routed Fluid container envelope around a SharedCounter
/// operation.
pub fn encode_counter_envelope(
  address: String,
  operation: CounterOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.CounterOperation(operation))
}

pub fn encode_counter_operation(operation: CounterOperation) -> Json {
  case operation {
    Increment(increment_amount) ->
      json.object([
        #("type", json.string("increment")),
        #("incrementAmount", json.int(increment_amount)),
      ])
  }
}

/// The routed Fluid container envelope around a PnCounter operation.
pub fn encode_pn_counter_envelope(
  address: String,
  operation: PnCounterOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.PnCounterOperation(operation))
}

pub fn encode_pn_counter_operation(operation: PnCounterOperation) -> Json {
  case operation {
    pn_counter_kernel.Update(amount, delta) ->
      json.object([
        #("type", json.string("pnCounterUpdate")),
        #("amount", json.int(amount)),
        #("delta", pn_counter_delta_json(delta)),
      ])
  }
}

/// The routed Fluid container envelope around a GCounter operation.
pub fn encode_g_counter_envelope(
  address: String,
  operation: GCounterOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.GCounterOperation(operation))
}

pub fn encode_g_counter_operation(operation: GCounterOperation) -> Json {
  case operation {
    g_counter_kernel.Increment(amount, delta) ->
      json.object([
        #("type", json.string("gCounterIncrement")),
        #("amount", json.int(amount)),
        #("delta", g_counter_delta_json(delta)),
      ])
  }
}

pub fn encode_lww_register_envelope(
  address: String,
  operation: LwwRegisterOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.LwwRegisterOperation(operation))
}

pub fn encode_lww_map_envelope(
  address: String,
  operation: LwwMapOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.LwwMapOperation(operation))
}

pub fn encode_lww_map_operation(operation: LwwMapOperation) -> Json {
  let #(tag, key, timestamp, delta, value) = case operation {
    lww_map_kernel.Set(key, value, timestamp, delta) -> #(
      "lwwMapSet",
      key,
      timestamp,
      delta,
      [#("value", json.string(value))],
    )
    lww_map_kernel.Remove(key, timestamp, delta) -> #(
      "lwwMapRemove",
      key,
      timestamp,
      delta,
      [],
    )
  }
  json.object(list.append(
    [
      #("type", json.string(tag)),
      #("key", json.string(key)),
      #("timestamp", json.int(timestamp)),
      #("delta", json.string(lww_map.to_json(delta) |> json.to_string)),
    ],
    value,
  ))
}

pub fn decode_lww_map_envelope(
  contents: Dynamic,
) -> Result(#(String, LwwMapOperation), List(decode.DecodeError)) {
  decode.run(contents, lww_map_envelope_decoder())
}

pub fn lww_map_envelope_decoder() -> Decoder(#(String, LwwMapOperation)) {
  routed_operation_decoder(lww_map_operation_decoder())
}

pub fn lww_map_operation_decoder() -> Decoder(LwwMapOperation) {
  use tag <- decode.field("type", decode.string)
  use key <- decode.field("key", decode.string)
  use timestamp <- decode.field("timestamp", decode.int)
  use encoded <- decode.field("delta", decode.string)
  case json.parse(encoded, lww_map_kernel.decoder()) {
    Error(_) ->
      decode.failure(
        lww_map_kernel.Remove(
          key,
          timestamp,
          lww_map.new(replica_id.new(""), crdt.LwwRegisterSpec("")),
        ),
        "LwwMapDelta",
      )
    Ok(delta) -> {
      use operation <- decode.then(case tag {
        "lwwMapSet" -> {
          use value <- decode.field("value", decode.string)
          decode.success(lww_map_kernel.Set(key, value, timestamp, delta))
        }
        "lwwMapRemove" ->
          decode.success(lww_map_kernel.Remove(key, timestamp, delta))
        _ ->
          decode.failure(
            lww_map_kernel.Remove(key, timestamp, delta),
            "lwwMapSet or lwwMapRemove",
          )
      })
      case lww_map_kernel.validate_operation(operation) {
        Ok(Nil) -> decode.success(operation)
        Error(_) ->
          decode.failure(operation, "matching single-key LWW map fragment")
      }
    }
  }
}

pub fn encode_lww_register_operation(operation: LwwRegisterOperation) -> Json {
  let lww_register_kernel.Set(value, timestamp, delta) = operation
  json.object([
    #("type", json.string("lwwRegisterSet")),
    #("value", json.string(value)),
    #("timestamp", json.int(timestamp)),
    #("delta", json.string(lww_register.to_json(delta) |> json.to_string)),
  ])
}

pub fn decode_lww_register_envelope(
  contents: Dynamic,
) -> Result(#(String, LwwRegisterOperation), List(decode.DecodeError)) {
  decode.run(contents, lww_register_envelope_decoder())
}

pub fn lww_register_envelope_decoder() -> Decoder(
  #(String, LwwRegisterOperation),
) {
  routed_operation_decoder(lww_register_operation_decoder())
}

pub fn lww_register_operation_decoder() -> Decoder(LwwRegisterOperation) {
  use tag <- decode.field("type", decode.string)
  use value <- decode.field("value", decode.string)
  use timestamp <- decode.field("timestamp", decode.int)
  use encoded <- decode.field("delta", decode.string)
  case json.parse(encoded, channel.lww_register_decoder()) {
    Ok(delta) -> {
      let operation = lww_register_kernel.Set(value, timestamp, delta)
      // Structural equality checks both intent fields without exposing the
      // opaque register. A write cannot use the empty bottom author.
      let metadata = {
        use stamp <- decode.then(decode.at(["state", "timestamp"], decode.int))
        use author <- decode.then(decode.at(
          ["state", "replica_id"],
          decode.string,
        ))
        decode.success(#(stamp, author))
      }
      case json.parse(encoded, metadata) {
        Ok(#(stamp, author))
          if tag == "lwwRegisterSet" && author != "" && timestamp == stamp
        ->
          case lww_register.value(delta) == value {
            True -> decode.success(operation)
            False -> decode.failure(operation, "matching LWW register value")
          }
        _ ->
          decode.failure(
            operation,
            "matching LWW register timestamp and author",
          )
      }
    }
    Error(_) ->
      decode.failure(
        lww_register_kernel.Set(
          value,
          timestamp,
          lww_register.new("", 0, replica_id.new("")),
        ),
        "LwwRegisterDelta",
      )
  }
}

pub fn encode_mv_register_envelope(
  address: String,
  operation: MvRegisterOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.MvRegisterOperation(operation))
}

pub fn encode_mv_register_operation(operation: MvRegisterOperation) -> Json {
  let mv_register_kernel.Set(value, delta) = operation
  json.object([
    #("type", json.string("mvRegisterSet")),
    #("value", json.string(value)),
    #("delta", json.string(mv_register.to_json(delta) |> json.to_string)),
  ])
}

pub fn decode_mv_register_envelope(
  contents: Dynamic,
) -> Result(#(String, MvRegisterOperation), List(decode.DecodeError)) {
  decode.run(contents, mv_register_envelope_decoder())
}

pub fn mv_register_envelope_decoder() -> Decoder(#(String, MvRegisterOperation)) {
  routed_operation_decoder(mv_register_operation_decoder())
}

pub fn mv_register_operation_decoder() -> Decoder(MvRegisterOperation) {
  use tag <- decode.field("type", decode.string)
  use value <- decode.field("value", decode.string)
  use encoded <- decode.field("delta", decode.string)
  case mv_register_kernel.decode_crdt(encoded) {
    Ok(delta) ->
      case tag == "mvRegisterSet" && mv_register.value(delta) == [value] {
        True -> decode.success(mv_register_kernel.Set(value, delta))
        False ->
          decode.failure(
            mv_register_kernel.Set(value, delta),
            "one matching MV-register write",
          )
      }
    Error(_) ->
      decode.failure(
        mv_register_kernel.Set(value, mv_register.new(replica_id.new(""))),
        "MvRegisterDelta",
      )
  }
}

/// The routed Fluid container envelope around an OrMap operation.
pub fn encode_or_map_envelope(
  address: String,
  operation: OrMapOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.OrMapOperation(operation))
}

pub fn encode_or_map_operation(operation: OrMapOperation) -> Json {
  case operation {
    or_map_kernel.AddMember(key, member, delta) ->
      json.object([
        #("type", json.string("orMapAddMember")),
        #("key", json.string(key)),
        #("member", json.string(member)),
        #("delta", delta_json(delta)),
      ])
    or_map_kernel.RemoveMember(key, member, delta) ->
      json.object([
        #("type", json.string("orMapRemoveMember")),
        #("key", json.string(key)),
        #("member", json.string(member)),
        #("delta", delta_json(delta)),
      ])
    or_map_kernel.Increment(key, amount, delta) ->
      json.object([
        #("type", json.string("orMapIncrement")),
        #("key", json.string(key)),
        #("amount", json.int(amount)),
        #("delta", delta_json(delta)),
      ])
    or_map_kernel.SetRegister(key, value, timestamp, delta) ->
      json.object([
        #("type", json.string("orMapSet")),
        #("key", json.string(key)),
        #("value", json.string(value)),
        #("timestamp", json.int(timestamp)),
        #("delta", delta_json(delta)),
      ])
    or_map_kernel.SetMvRegister(key, value, delta) ->
      json.object([
        #("type", json.string("orMapSetMvRegister")),
        #("key", json.string(key)),
        #("value", json.string(value)),
        #("delta", delta_json(delta)),
      ])
    or_map_kernel.Remove(key, delta) ->
      json.object([
        #("type", json.string("orMapRemove")),
        #("key", json.string(key)),
        #("delta", delta_json(delta)),
      ])
  }
}

pub fn encode_or_set_envelope(
  address: String,
  operation: OrSetOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.OrSetOperation(operation))
}

pub fn encode_or_set_operation(operation: OrSetOperation) -> Json {
  case operation {
    or_set_kernel.Add(element, delta) ->
      json.object([
        #("type", json.string("orSetAdd")),
        #("element", json.string(element)),
        #("delta", or_set_delta_json(delta)),
      ])
    or_set_kernel.Remove(element, delta) ->
      json.object([
        #("type", json.string("orSetRemove")),
        #("element", json.string(element)),
        #("delta", or_set_delta_json(delta)),
      ])
  }
}

pub fn encode_g_set_envelope(
  address: String,
  operation: GSetOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.GSetOperation(operation))
}

pub fn encode_g_set_operation(operation: GSetOperation) -> Json {
  case operation {
    g_set_kernel.Add(element, delta) ->
      json.object([
        #("type", json.string("gSetAdd")),
        #("element", json.string(element)),
        #("delta", g_set_delta_json(delta)),
      ])
  }
}

pub fn encode_two_p_set_envelope(
  address: String,
  operation: TwoPSetOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.TwoPSetOperation(operation))
}

pub fn encode_two_p_set_operation(operation: TwoPSetOperation) -> Json {
  case operation {
    two_p_set_kernel.Add(element, delta) ->
      json.object([
        #("type", json.string("twoPSetAdd")),
        #("element", json.string(element)),
        #("delta", two_p_set_delta_json(delta)),
      ])
    two_p_set_kernel.Remove(element, delta) ->
      json.object([
        #("type", json.string("twoPSetRemove")),
        #("element", json.string(element)),
        #("delta", two_p_set_delta_json(delta)),
      ])
  }
}

pub fn encode_register_map_envelope(
  address: String,
  operation: WriteOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.RegisterMapOperation(operation))
}

pub fn encode_register_map_operation(operation: WriteOperation) -> Json {
  case operation {
    Write(key, value, reference_sequence_number) ->
      json.object([
        #("type", json.string("registerMapWrite")),
        #("key", json.string(key)),
        #(
          "value",
          json.object([
            #("type", json.string("Plain")),
            #("value", value),
          ]),
        ),
        #("refSeq", json.int(reference_sequence_number)),
      ])
  }
}

pub fn encode_claim_envelope(
  address: String,
  operation: ClaimOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.ClaimsOperation(operation))
}

pub fn encode_claim_operation(operation: ClaimOperation) -> Json {
  case operation {
    Claim(key, value, reference_sequence_number) ->
      json.object([
        #("type", json.string("claim")),
        #("key", json.string(key)),
        #(
          "value",
          json.object([
            #("type", json.string("Plain")),
            #("value", value),
          ]),
        ),
        #("refSeq", json.int(reference_sequence_number)),
      ])
  }
}

/// Encode a json0 operation envelope. It contains the reference sequence number
/// that the components were written against, and the json0 component array.
pub fn encode_json_ot_operation(operation: JsonOtWireOperation) -> Json {
  json.object([
    #("refSeq", json.int(operation.reference_sequence_number)),
    #("components", json_ot.operation_to_json(operation.components)),
  ])
}

/// Encode a rich-text operation envelope. It contains the reference sequence
/// number that the delta was written against, and the canonical Quill Delta
/// JSON array of that delta.
pub fn encode_rich_text_ot_operation(
  operation: RichTextOtWireOperation,
) -> Json {
  json.object([
    #("refSeq", json.int(operation.reference_sequence_number)),
    #("delta", rich_text_ot.delta_to_json(operation.delta)),
  ])
}

pub fn encode_task_manager_envelope(
  address: String,
  operation: TaskManagerOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.TaskManagerOperation(operation))
}

pub fn encode_task_manager_operation(operation: TaskManagerOperation) -> Json {
  case operation {
    task_manager_kernel.Volunteer(task_id) ->
      json.object([
        #("type", json.string("taskVolunteer")),
        #("taskId", json.string(task_id)),
      ])
    task_manager_kernel.Abandon(task_id) ->
      json.object([
        #("type", json.string("taskAbandon")),
        #("taskId", json.string(task_id)),
      ])
    task_manager_kernel.Complete(task_id) ->
      json.object([
        #("type", json.string("taskComplete")),
        #("taskId", json.string(task_id)),
      ])
  }
}

/// Encode a SharedDirectory operation. Every variant carries `path`, which is
/// the absolute directory address, and `mid`, which is the `message_id` of the
/// kernel. `mid` is the client-sequence identity of the operation. A remote
/// client needs it for the stale-instance filter and for the sibling order.
pub fn encode_directory_operation(
  operation: DirectoryOperation,
  message_id: Int,
) -> Json {
  case operation {
    directory_kernel.Set(path, key, value) ->
      json.object([
        #("type", json.string("dirSet")),
        #("path", json.string(path)),
        #("key", json.string(key)),
        #(
          "value",
          json.object([#("type", json.string("Plain")), #("value", value)]),
        ),
        #("mid", json.int(message_id)),
      ])
    directory_kernel.Delete(path, key) ->
      json.object([
        #("type", json.string("dirDelete")),
        #("path", json.string(path)),
        #("key", json.string(key)),
        #("mid", json.int(message_id)),
      ])
    directory_kernel.Clear(path) ->
      json.object([
        #("type", json.string("dirClear")),
        #("path", json.string(path)),
        #("mid", json.int(message_id)),
      ])
    directory_kernel.CreateSubDirectory(path, name) ->
      json.object([
        #("type", json.string("dirCreateSub")),
        #("path", json.string(path)),
        #("name", json.string(name)),
        #("mid", json.int(message_id)),
      ])
    directory_kernel.DeleteSubDirectory(path, name) ->
      json.object([
        #("type", json.string("dirDeleteSub")),
        #("path", json.string(path)),
        #("name", json.string(name)),
        #("mid", json.int(message_id)),
      ])
  }
}

fn directory_operation_decoder() -> Decoder(channel.ChannelOperation) {
  use operation_type <- decode.field("type", decode.string)
  use path <- decode.field("path", decode.string)
  use message_id <- decode.field("mid", decode.int)
  case operation_type {
    "dirSet" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", plain_value_decoder())
      decode.success(channel.DirectoryOperation(
        directory_kernel.Set(path, key, value),
        message_id,
      ))
    }
    "dirDelete" -> {
      use key <- decode.field("key", decode.string)
      decode.success(channel.DirectoryOperation(
        directory_kernel.Delete(path, key),
        message_id,
      ))
    }
    "dirClear" ->
      decode.success(channel.DirectoryOperation(
        directory_kernel.Clear(path),
        message_id,
      ))
    "dirCreateSub" -> {
      use name <- decode.field("name", decode.string)
      decode.success(channel.DirectoryOperation(
        directory_kernel.CreateSubDirectory(path, name),
        message_id,
      ))
    }
    "dirDeleteSub" -> {
      use name <- decode.field("name", decode.string)
      decode.success(channel.DirectoryOperation(
        directory_kernel.DeleteSubDirectory(path, name),
        message_id,
      ))
    }
    _ ->
      decode.failure(
        channel.DirectoryOperation(directory_kernel.Clear(path), message_id),
        "DirectoryOp",
      )
  }
}

/// The routed Fluid container envelope around a PactMap operation.
pub fn encode_pact_map_envelope(
  address: String,
  operation: pact_map_kernel.PactMapOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.PactMapOperation(operation))
}

/// Encode a PactMap operation. The value of a `Set` operation is an
/// `Option(Json)`. `None` is a true tombstone, which is not the same as
/// `Some(null)`, and it gets the `Absent` tag.
pub fn encode_pact_map_operation(
  operation: pact_map_kernel.PactMapOperation,
) -> Json {
  case operation {
    pact_map_kernel.Set(key, value, reference_sequence_number) ->
      json.object([
        #("type", json.string("pactMapSet")),
        #("key", json.string(key)),
        #("value", encode_pact_map_value(value)),
        #("refSeq", json.int(reference_sequence_number)),
      ])
    pact_map_kernel.Accept(key) ->
      json.object([
        #("type", json.string("pactMapAccept")),
        #("key", json.string(key)),
      ])
  }
}

fn encode_pact_map_value(value: option.Option(Json)) -> Json {
  case value {
    Some(inner) ->
      json.object([#("type", json.string("Plain")), #("value", inner)])
    None -> json.object([#("type", json.string("Absent"))])
  }
}

pub fn decode_pact_map_envelope(
  contents: Dynamic,
) -> Result(
  #(String, pact_map_kernel.PactMapOperation),
  List(decode.DecodeError),
) {
  decode.run(contents, pact_map_envelope_decoder())
}

pub fn pact_map_envelope_decoder() -> Decoder(
  #(String, pact_map_kernel.PactMapOperation),
) {
  routed_operation_decoder(pact_map_operation_decoder())
}

pub fn pact_map_operation_decoder() -> Decoder(pact_map_kernel.PactMapOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "pactMapSet" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", pact_map_value_decoder())
      use reference_sequence_number <- decode.field("refSeq", decode.int)
      decode.success(pact_map_kernel.Set(key, value, reference_sequence_number))
    }
    "pactMapAccept" -> {
      use key <- decode.field("key", decode.string)
      decode.success(pact_map_kernel.Accept(key))
    }
    _ -> decode.failure(pact_map_kernel.Accept(""), "PactMapOp")
  }
}

fn pact_map_value_decoder() -> Decoder(option.Option(Json)) {
  use value_type <- decode.field("type", decode.string)
  case value_type {
    "Plain" ->
      decode.field("value", wire.json_value_decoder(), fn(inner) {
        decode.success(Some(inner))
      })
    "Absent" -> decode.success(None)
    _ -> decode.failure(None, "PactMapValue")
  }
}

/// The routed Fluid container envelope around a FIFO work queue
/// operation.
pub fn encode_fifo_work_queue_envelope(
  address: String,
  operation: FifoWorkQueueOperation,
) -> Result(Json, fluid_container.ContainerError) {
  encode_channel_envelope(address, channel.FifoWorkQueueOperation(operation))
}

pub fn encode_fifo_work_queue_operation(
  operation: FifoWorkQueueOperation,
) -> Json {
  case operation {
    fifo_work_queue_kernel.Add(value) ->
      json.object([
        #("type", json.string("fifoWorkQueueAdd")),
        #("value", value),
      ])
    fifo_work_queue_kernel.Acquire(acquire_id) ->
      json.object([
        #("type", json.string("fifoWorkQueueAcquire")),
        #("acquireId", json.string(acquire_id)),
      ])
    fifo_work_queue_kernel.Complete(acquire_id) ->
      json.object([
        #("type", json.string("fifoWorkQueueComplete")),
        #("acquireId", json.string(acquire_id)),
      ])
    fifo_work_queue_kernel.Release(acquire_id) ->
      json.object([
        #("type", json.string("fifoWorkQueueRelease")),
        #("acquireId", json.string(acquire_id)),
      ])
  }
}

pub fn decode_fifo_work_queue_envelope(
  contents: Dynamic,
) -> Result(#(String, FifoWorkQueueOperation), List(decode.DecodeError)) {
  decode.run(contents, fifo_work_queue_envelope_decoder())
}

pub fn fifo_work_queue_envelope_decoder() -> Decoder(
  #(String, FifoWorkQueueOperation),
) {
  routed_operation_decoder(fifo_work_queue_operation_decoder())
}

pub fn fifo_work_queue_operation_decoder() -> Decoder(FifoWorkQueueOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "fifoWorkQueueAdd" -> {
      use value <- decode.field("value", wire.json_value_decoder())
      decode.success(fifo_work_queue_kernel.Add(value))
    }
    "fifoWorkQueueAcquire" -> {
      use acquire_id <- decode.field("acquireId", decode.string)
      decode.success(fifo_work_queue_kernel.Acquire(acquire_id))
    }
    "fifoWorkQueueComplete" -> {
      use acquire_id <- decode.field("acquireId", decode.string)
      decode.success(fifo_work_queue_kernel.Complete(acquire_id))
    }
    "fifoWorkQueueRelease" -> {
      use acquire_id <- decode.field("acquireId", decode.string)
      decode.success(fifo_work_queue_kernel.Release(acquire_id))
    }
    _ ->
      decode.failure(
        fifo_work_queue_kernel.Acquire(""),
        "FifoWorkQueueOperation",
      )
  }
}

pub fn sequence_crdt_operation_decoder() -> Decoder(SequenceCrdtOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "sequenceCrdtInsert" -> {
      use index <- decode.field("index", decode.int)
      use value <- decode.field("value", wire.json_value_decoder())
      use delta <- decode.field("delta", sequence_crdt_delta_decoder())
      decode.success(sequence_crdt_kernel.Insert(index, value, delta))
    }
    "sequenceCrdtDelete" -> {
      use index <- decode.field("index", decode.int)
      use delta <- decode.field("delta", sequence_crdt_delta_decoder())
      decode.success(sequence_crdt_kernel.Delete(index, delta))
    }
    "sequenceCrdtMove" -> {
      use from_index <- decode.field("fromIndex", decode.int)
      use to_index <- decode.field("toIndex", decode.int)
      use delta <- decode.field("delta", sequence_crdt_delta_decoder())
      decode.success(sequence_crdt_kernel.Move(from_index, to_index, delta))
    }
    "sequenceCrdtReplace" -> {
      use index <- decode.field("index", decode.int)
      use value <- decode.field("value", wire.json_value_decoder())
      use delta <- decode.field("delta", sequence_crdt_delta_decoder())
      decode.success(sequence_crdt_kernel.Replace(index, value, delta))
    }
    _ ->
      decode.failure(
        sequence_crdt_kernel.Delete(0, default_sequence_crdt_delta()),
        "SequenceCrdtOp",
      )
  }
}

/// Decode the wire tag of a `TextCrdtOperation`. The diagnostic intent fields,
/// which are the indexes, the ranges, and the value, travel with the
/// authoritative CRDT `delta`. A `delta` that is malformed or absent fails this
/// decoder, and thus fails stage two of the decode, before the operation
/// reaches the kernel.
pub fn text_crdt_operation_decoder() -> Decoder(TextCrdtOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "textCrdtInsert" -> {
      use index <- decode.field("index", decode.int)
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", text_crdt_delta_decoder())
      decode.success(text_crdt_kernel.Insert(index, value, delta))
    }
    "textCrdtDeleteRange" -> {
      use start <- decode.field("start", decode.int)
      use end <- decode.field("end", decode.int)
      use delta <- decode.field("delta", text_crdt_delta_decoder())
      decode.success(text_crdt_kernel.DeleteRange(start, end, delta))
    }
    "textCrdtReplaceRange" -> {
      use start <- decode.field("start", decode.int)
      use end <- decode.field("end", decode.int)
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", text_crdt_delta_decoder())
      decode.success(text_crdt_kernel.ReplaceRange(start, end, value, delta))
    }
    "textCrdtAppend" -> {
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", text_crdt_delta_decoder())
      decode.success(text_crdt_kernel.Append(value, delta))
    }
    _ ->
      decode.failure(
        text_crdt_kernel.DeleteRange(0, 0, default_text_crdt_delta()),
        "TextCrdtOp",
      )
  }
}

pub fn encode_sequence_crdt_operation(
  operation: SequenceCrdtOperation,
) -> Json {
  case operation {
    sequence_crdt_kernel.Insert(index, value, delta) ->
      json.object([
        #("type", json.string("sequenceCrdtInsert")),
        #("index", json.int(index)),
        #("value", value),
        #("delta", sequence_crdt_delta_json(delta)),
      ])
    sequence_crdt_kernel.Delete(index, delta) ->
      json.object([
        #("type", json.string("sequenceCrdtDelete")),
        #("index", json.int(index)),
        #("delta", sequence_crdt_delta_json(delta)),
      ])
    sequence_crdt_kernel.Move(from_index, to_index, delta) ->
      json.object([
        #("type", json.string("sequenceCrdtMove")),
        #("fromIndex", json.int(from_index)),
        #("toIndex", json.int(to_index)),
        #("delta", sequence_crdt_delta_json(delta)),
      ])
    sequence_crdt_kernel.Replace(index, value, delta) ->
      json.object([
        #("type", json.string("sequenceCrdtReplace")),
        #("index", json.int(index)),
        #("value", value),
        #("delta", sequence_crdt_delta_json(delta)),
      ])
  }
}

/// Encode a `TextCrdtOperation` for the wire. Every constructor carries the
/// diagnostic intent fields, which are the indexes, the ranges, and the value,
/// with the authoritative CRDT `delta`. A remote replica applies `delta`. It
/// never applies a diagnostic field.
pub fn encode_text_crdt_operation(operation: TextCrdtOperation) -> Json {
  case operation {
    text_crdt_kernel.Insert(index, value, delta) ->
      json.object([
        #("type", json.string("textCrdtInsert")),
        #("index", json.int(index)),
        #("value", json.string(value)),
        #("delta", text_crdt_delta_json(delta)),
      ])
    text_crdt_kernel.DeleteRange(start, end, delta) ->
      json.object([
        #("type", json.string("textCrdtDeleteRange")),
        #("start", json.int(start)),
        #("end", json.int(end)),
        #("delta", text_crdt_delta_json(delta)),
      ])
    text_crdt_kernel.ReplaceRange(start, end, value, delta) ->
      json.object([
        #("type", json.string("textCrdtReplaceRange")),
        #("start", json.int(start)),
        #("end", json.int(end)),
        #("value", json.string(value)),
        #("delta", text_crdt_delta_json(delta)),
      ])
    text_crdt_kernel.Append(value, delta) ->
      json.object([
        #("type", json.string("textCrdtAppend")),
        #("value", json.string(value)),
        #("delta", text_crdt_delta_json(delta)),
      ])
  }
}

fn delta_json(delta: or_map_kernel.ORMapDelta) -> Json {
  json.string(json.to_string(or_map.delta_to_json(delta)))
}

fn or_set_delta_json(delta: or_set.ORSet(String)) -> Json {
  json.string(json.to_string(or_set.to_json(delta)))
}

fn g_set_delta_json(delta: g_set.GSet(String)) -> Json {
  json.string(json.to_string(g_set.to_json(delta)))
}

fn two_p_set_delta_json(delta: two_p_set.TwoPSet(String)) -> Json {
  json.string(json.to_string(two_p_set.to_json(delta)))
}

fn pn_counter_delta_json(delta: pn_counter.PNCounter) -> Json {
  json.string(json.to_string(pn_counter.to_json(delta)))
}

fn g_counter_delta_json(delta: g_counter.GCounter) -> Json {
  json.string(json.to_string(g_counter.to_json(delta)))
}

fn sequence_crdt_delta_json(delta: sequence.Sequence(Json)) -> Json {
  json.string(json.to_string(sequence.to_json(delta, fn(value) { value })))
}

fn text_crdt_delta_json(delta: text.Text) -> Json {
  json.string(json.to_string(text.to_json(delta)))
}

/// Decode the `contents` of a sequenced `"op"` message into
/// `#(address, MapOperation)`.
pub fn decode_map_envelope(
  contents: Dynamic,
) -> Result(#(String, MapOperation), List(decode.DecodeError)) {
  decode.run(contents, map_envelope_decoder())
}

pub fn map_envelope_decoder() -> Decoder(#(String, MapOperation)) {
  routed_operation_decoder(map_operation_decoder())
}

pub fn map_operation_decoder() -> Decoder(MapOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "set" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", plain_value_decoder())
      decode.success(Set(key, value))
    }
    "delete" -> {
      use key <- decode.field("key", decode.string)
      decode.success(Delete(key))
    }
    "clear" -> decode.success(Clear)
    _ -> decode.failure(Clear, "MapOp")
  }
}

/// Decode the `contents` of a sequenced `"op"` message into
/// `#(address, CounterOperation)`.
pub fn decode_counter_envelope(
  contents: Dynamic,
) -> Result(#(String, CounterOperation), List(decode.DecodeError)) {
  decode.run(contents, counter_envelope_decoder())
}

pub fn counter_envelope_decoder() -> Decoder(#(String, CounterOperation)) {
  routed_operation_decoder(counter_operation_decoder())
}

pub fn counter_operation_decoder() -> Decoder(CounterOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "increment" -> {
      use increment_amount <- decode.field("incrementAmount", decode.int)
      decode.success(Increment(increment_amount))
    }
    _ -> decode.failure(Increment(0), "CounterOp")
  }
}

/// Decode the `contents` of a sequenced `"op"` message into
/// `#(address, PnCounterOperation)`.
pub fn decode_pn_counter_envelope(
  contents: Dynamic,
) -> Result(#(String, PnCounterOperation), List(decode.DecodeError)) {
  decode.run(contents, pn_counter_envelope_decoder())
}

pub fn pn_counter_envelope_decoder() -> Decoder(#(String, PnCounterOperation)) {
  routed_operation_decoder(pn_counter_operation_decoder())
}

pub fn pn_counter_operation_decoder() -> Decoder(PnCounterOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "pnCounterUpdate" -> {
      use amount <- decode.field("amount", decode.int)
      use delta <- decode.field("delta", pn_counter_delta_decoder())
      decode.success(pn_counter_kernel.Update(amount, delta))
    }
    _ ->
      decode.failure(
        pn_counter_kernel.Update(0, default_pn_counter_delta()),
        "PnCounterOp",
      )
  }
}

/// Decode the `contents` of a sequenced `"op"` message into
/// `#(address, GCounterOperation)`.
pub fn decode_g_counter_envelope(
  contents: Dynamic,
) -> Result(#(String, GCounterOperation), List(decode.DecodeError)) {
  decode.run(contents, g_counter_envelope_decoder())
}

pub fn g_counter_envelope_decoder() -> Decoder(#(String, GCounterOperation)) {
  routed_operation_decoder(g_counter_operation_decoder())
}

/// The grow-only counter accepts one operation type. The decoder rejects a
/// negative intent amount, because the public API cannot produce one, and a
/// fragment whose per-replica counts do not decode. It does not require the
/// count of the fragment to equal the intent amount: the fragment is
/// cumulative, and it thus carries the total of that replica.
pub fn g_counter_operation_decoder() -> Decoder(GCounterOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "gCounterIncrement" -> {
      use amount <- decode.field("amount", non_negative_int_decoder())
      use delta <- decode.field("delta", g_counter_delta_decoder())
      decode.success(g_counter_kernel.Increment(amount, delta))
    }
    _ ->
      decode.failure(
        g_counter_kernel.Increment(0, default_g_counter_delta()),
        "GCounterOp",
      )
  }
}

fn non_negative_int_decoder() -> Decoder(Int) {
  use value <- decode.then(decode.int)
  case value >= 0 {
    True -> decode.success(value)
    False -> decode.failure(0, "a non-negative integer")
  }
}

pub fn or_map_operation_decoder() -> Decoder(OrMapOperation) {
  use operation <- decode.then(or_map_intent_decoder())
  case or_map_kernel.validate_operation_intent(operation) {
    Ok(Nil) -> decode.success(operation)
    Error(_) -> decode.failure(operation, "OR-map intent matching its delta")
  }
}

fn or_map_intent_decoder() -> Decoder(OrMapOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "orMapIncrement" -> {
      use key <- decode.field("key", decode.string)
      use amount <- decode.field("amount", decode.int)
      use delta <- decode.field("delta", or_map_delta_decoder())
      checked_or_map_operation(
        or_map_kernel.Increment(key, amount, delta),
        delta,
      )
    }

    "orMapSet" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", decode.string)
      use timestamp <- decode.field("timestamp", decode.int)
      use delta <- decode.field("delta", or_map_delta_decoder())
      checked_or_map_operation(
        or_map_kernel.SetRegister(key, value, timestamp, delta),
        delta,
      )
    }
    "orMapSetMvRegister" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", decode.string)
      use delta <- decode.field("delta", or_map_delta_decoder())
      decode.success(or_map_kernel.SetMvRegister(key, value, delta))
    }
    "orMapRemove" -> {
      use key <- decode.field("key", decode.string)
      use delta <- decode.field("delta", or_map_delta_decoder())
      checked_or_map_operation(or_map_kernel.Remove(key, delta), delta)
    }
    "orMapAddMember" | "orMapRemoveMember" -> {
      use key <- decode.field("key", decode.string)
      use member <- decode.field("member", decode.string)
      use encoded <- decode.field("delta", decode.string)
      case or_map_set_leaf.decode_delta(encoded) {
        Error(_) ->
          decode.failure(
            or_map_kernel.Remove("", default_or_map_delta()),
            "ORMap set delta",
          )
        Ok(delta) -> {
          let operation = case operation_type {
            "orMapAddMember" -> or_map_kernel.AddMember(key, member, delta)
            _ -> or_map_kernel.RemoveMember(key, member, delta)
          }
          validated_set_operation(operation)
        }
      }
    }
    _ ->
      decode.failure(
        or_map_kernel.Remove("", default_or_map_delta()),
        "OrMapOp",
      )
  }
}

pub fn or_set_operation_decoder() -> Decoder(OrSetOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "orSetAdd" -> {
      use element <- decode.field("element", decode.string)
      use delta <- decode.field("delta", or_set_delta_decoder())
      let operation: OrSetOperation = or_set_kernel.Add(element, delta)
      decode.success(operation)
    }
    "orSetRemove" -> {
      use element <- decode.field("element", decode.string)
      use delta <- decode.field("delta", or_set_delta_decoder())
      let operation: OrSetOperation = or_set_kernel.Remove(element, delta)
      decode.success(operation)
    }
    _ ->
      decode.failure(
        or_set_kernel.Remove("", default_or_set_delta()),
        "OrSetOp",
      )
  }
}

pub fn g_set_operation_decoder() -> Decoder(GSetOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "gSetAdd" -> {
      use element <- decode.field("element", decode.string)
      use delta <- decode.field("delta", g_set_delta_decoder())
      let operation: GSetOperation = g_set_kernel.Add(element, delta)
      decode.success(operation)
    }
    _ -> decode.failure(g_set_kernel.Add("", default_g_set_delta()), "GSetOp")
  }
}

pub fn two_p_set_operation_decoder() -> Decoder(TwoPSetOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "twoPSetAdd" -> {
      use element <- decode.field("element", decode.string)
      use delta <- decode.field("delta", two_p_set_delta_decoder())
      let operation: TwoPSetOperation = two_p_set_kernel.Add(element, delta)
      decode.success(operation)
    }
    "twoPSetRemove" -> {
      use element <- decode.field("element", decode.string)
      use delta <- decode.field("delta", two_p_set_delta_decoder())
      let operation: TwoPSetOperation = two_p_set_kernel.Remove(element, delta)
      decode.success(operation)
    }
    _ ->
      decode.failure(
        two_p_set_kernel.Add("", default_two_p_set_delta()),
        "TwoPSetOp",
      )
  }
}

pub fn register_map_operation_decoder() -> Decoder(WriteOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "registerMapWrite" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", plain_value_decoder())
      use reference_sequence_number <- decode.field("refSeq", decode.int)
      decode.success(Write(key, value, reference_sequence_number))
    }
    _ -> decode.failure(Write("", json.null(), 0), "RegisterMapOp")
  }
}

pub fn claim_operation_decoder() -> Decoder(ClaimOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "claim" -> {
      use key <- decode.field("key", decode.string)
      use value <- decode.field("value", plain_value_decoder())
      use reference_sequence_number <- decode.field("refSeq", decode.int)
      decode.success(Claim(key, value, reference_sequence_number))
    }
    _ -> decode.failure(Claim("", json.null(), 0), "ClaimOp")
  }
}

pub fn json_ot_operation_decoder() -> Decoder(JsonOtWireOperation) {
  use reference_sequence_number <- decode.field("refSeq", decode.int)
  use components <- decode.field("components", json_ot.operation_decoder())
  decode.success(JsonOtWireOperation(reference_sequence_number, components))
}

/// Decode a JSON OT operation without discarding instruction validation errors.
pub fn parse_json_ot_operation(
  raw: String,
) -> Result(JsonOtWireOperation, json_ot.OtError) {
  json.parse(raw, {
    use reference_sequence_number <- decode.field("refSeq", decode.int)
    use components <- decode.field(
      "components",
      json_ot.operation_result_decoder(),
    )
    decode.success(
      result.map(components, JsonOtWireOperation(reference_sequence_number, _)),
    )
  })
  |> result.replace_error(json_ot.MalformedComponent(
    "invalid JSON OT wire operation",
  ))
  |> result.flatten
}

/// A strict decoder for a rich-text operation envelope. The `delta` field must
/// decode as a correct Quill Delta, which is an array of insert, delete, and
/// retain operations. A malformed delta fails the whole decode. The decoder
/// does not drop the operation.
pub fn rich_text_ot_operation_decoder() -> Decoder(RichTextOtWireOperation) {
  use reference_sequence_number <- decode.field("refSeq", decode.int)
  use delta <- decode.field("delta", rich_text_ot_delta_decoder())
  decode.success(RichTextOtWireOperation(reference_sequence_number, delta))
}

fn rich_text_ot_delta_decoder() -> Decoder(rich_text_ot.Delta) {
  use raw <- decode.then(json_ot.decoder())
  case rich_text_ot.delta_from_json(raw) {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(rich_text_ot.empty_delta(), "RichTextOtDelta")
  }
}

pub fn task_manager_operation_decoder() -> Decoder(TaskManagerOperation) {
  use operation_type <- decode.field("type", decode.string)
  case operation_type {
    "taskVolunteer" -> {
      use task_id <- decode.field("taskId", decode.string)
      decode.success(task_manager_kernel.Volunteer(task_id))
    }
    "taskAbandon" -> {
      use task_id <- decode.field("taskId", decode.string)
      decode.success(task_manager_kernel.Abandon(task_id))
    }
    "taskComplete" -> {
      use task_id <- decode.field("taskId", decode.string)
      decode.success(task_manager_kernel.Complete(task_id))
    }
    _ -> decode.failure(task_manager_kernel.Volunteer(""), "TaskManagerOp")
  }
}

fn or_map_delta_decoder() -> Decoder(or_map_kernel.ORMapDelta) {
  use encoded <- decode.then(decode.string)
  let decoded = case or_map_spec_name(encoded) {
    Ok("or_set") ->
      or_map_set_leaf.decode_delta(encoded) |> result.map_error(fn(_) { Nil })
    Ok(_) -> or_map.delta_from_json(encoded) |> result.map_error(fn(_) { Nil })
    Error(_) -> Error(Nil)
  }
  case decoded {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(default_or_map_delta(), "ORMapDelta")
  }
}

fn or_map_spec_name(encoded: String) -> Result(String, Nil) {
  use spec <- result.try(
    json.parse(encoded, decode.at(["state", "spec"], decode.string))
    |> result.map_error(fn(_) { Nil }),
  )
  json.parse(spec, {
    use name <- decode.field("type", decode.string)
    decode.success(name)
  })
  |> result.map_error(fn(_) { Nil })
}

fn checked_or_map_operation(
  operation: OrMapOperation,
  delta: or_map_kernel.ORMapDelta,
) -> Decoder(OrMapOperation) {
  case or_map_spec_name(or_map.delta_to_json(delta) |> json.to_string) {
    Ok("or_set") -> validated_set_operation(operation)
    _ -> decode.success(operation)
  }
}

fn validated_set_operation(
  operation: OrMapOperation,
) -> Decoder(OrMapOperation) {
  case or_map_kernel.validate_operation(or_map_kernel.OrSetMode, operation) {
    Ok(Nil) -> decode.success(operation)
    Error(_) -> decode.failure(operation, "ORMap set operation intent")
  }
}

fn default_or_map_delta() -> or_map_kernel.ORMapDelta {
  or_map.new(replica_id.new(""), crdt.PnCounterSpec)
  |> or_map.empty_delta
}

fn or_set_delta_decoder() -> Decoder(or_set.ORSet(String)) {
  use encoded <- decode.then(decode.string)
  case or_set.from_json(encoded) {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(default_or_set_delta(), "ORSetDelta")
  }
}

fn default_or_set_delta() -> or_set.ORSet(String) {
  or_set.new(replica_id.new(""))
}

fn g_set_delta_decoder() -> Decoder(g_set.GSet(String)) {
  use encoded <- decode.then(decode.string)
  case g_set.from_json(encoded) {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(default_g_set_delta(), "GSetDelta")
  }
}

fn default_g_set_delta() -> g_set.GSet(String) {
  g_set.new()
}

fn two_p_set_delta_decoder() -> Decoder(two_p_set.TwoPSet(String)) {
  use encoded <- decode.then(decode.string)
  case two_p_set.from_json(encoded) {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(default_two_p_set_delta(), "TwoPSetDelta")
  }
}

fn pn_counter_delta_decoder() -> Decoder(pn_counter.PNCounter) {
  use encoded <- decode.then(decode.string)
  case pn_counter.from_json(encoded) {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(default_pn_counter_delta(), "PNCounterDelta")
  }
}

fn g_counter_delta_decoder() -> Decoder(g_counter.GCounter) {
  use encoded <- decode.then(decode.string)
  case g_counter.from_json(encoded) {
    Ok(delta) -> decode.success(delta)
    Error(_) -> decode.failure(default_g_counter_delta(), "GCounterDelta")
  }
}

fn sequence_crdt_delta_decoder() -> Decoder(sequence.Sequence(Json)) {
  use encoded <- decode.then(decode.string)
  case json.parse(encoded, sequence_crdt_delta_shape_decoder()) {
    Error(_) ->
      decode.failure(default_sequence_crdt_delta(), "SequenceCrdtDelta")
    Ok(Nil) ->
      case sequence.from_json(encoded, wire.json_value_decoder()) {
        Ok(delta) -> decode.success(delta)
        Error(_) ->
          decode.failure(default_sequence_crdt_delta(), "SequenceCrdtDelta")
      }
  }
}

fn sequence_crdt_delta_shape_decoder() -> Decoder(Nil) {
  use frontier <- decode.then(decode.at(
    ["state", "frontier"],
    version_vector.decoder(),
  ))
  use forwardings <- decode.then(decode.at(
    ["state", "forwardings"],
    decode.list(decode.dynamic),
  ))
  use segment_kinds <- decode.then(decode.at(
    ["state", "segments"],
    decode.list({
      use kind <- decode.field("kind", decode.string)
      decode.success(kind)
    }),
  ))
  case
    version_vector.is_empty(frontier)
    && list.is_empty(forwardings)
    && list.all(segment_kinds, fn(kind) { kind == "item" })
  {
    True -> decode.success(Nil)
    False -> decode.failure(Nil, "SequenceCrdtDelta")
  }
}

// `lattice_text` 1.0.0 stores its backing `lattice_sequence.Sequence(String)`
// and serializes it with `sequence.to_json`, so a `Text` delta is wire-shaped
// identically to a `Sequence` delta. Reusing `sequence_crdt_delta_shape_decoder`
// here checks the same invariant an authentic operation delta must hold: empty
// frontier, no forwardings, and item-only segments. A delta failing that
// shape check — most notably a compacted state, which has tombstones and a
// non-empty frontier — is rejected before `text.from_json` ever runs, so a
// forged "delta" can't smuggle a full (and potentially stale-relative)
// state into a channel operation.
fn text_crdt_delta_decoder() -> Decoder(text.Text) {
  use encoded <- decode.then(decode.string)
  case json.parse(encoded, sequence_crdt_delta_shape_decoder()) {
    Error(_) -> decode.failure(default_text_crdt_delta(), "TextCrdtDelta")
    Ok(Nil) ->
      case text.from_json(encoded) {
        Ok(delta) -> decode.success(delta)
        Error(_) -> decode.failure(default_text_crdt_delta(), "TextCrdtDelta")
      }
  }
}

fn default_pn_counter_delta() -> pn_counter.PNCounter {
  pn_counter.new(replica_id.new(""))
}

fn default_g_counter_delta() -> g_counter.GCounter {
  g_counter.new(replica_id.new(""))
}

fn default_sequence_crdt_delta() -> sequence.Sequence(Json) {
  sequence.new(replica_id.new(""))
}

fn default_text_crdt_delta() -> text.Text {
  text.new(replica_id.new(""))
}

fn default_two_p_set_delta() -> two_p_set.TwoPSet(String) {
  two_p_set.new()
}

/// A `Plain` value carries an opaque kernel `Json` payload. This decoder does
/// not interpret a handle marker, for example `{"type":"Shared", ...}`. The
/// full runtime must materialize such a marker. This decoder accepts a `Plain`
/// marker only.
fn plain_value_decoder() -> Decoder(Json) {
  use value_type <- decode.field("type", decode.string)
  case value_type {
    "Plain" -> decode.field("value", wire.json_value_decoder(), decode.success)
    _ -> decode.failure(json.null(), "PlainValue")
  }
}

pub fn attach_envelope_decoder() -> Decoder(OperationContents) {
  use contents <- decode.then(decode.dynamic)
  case decode_operation_contents(contents) {
    Ok(AttachOperation(..) as operation) -> decode.success(operation)
    _ ->
      decode.failure(
        AttachOperation(address: "", snapshot: channel.MapSnapshot([])),
        "AttachEnvelope",
      )
  }
}

pub fn decode_operation_contents(
  contents: Dynamic,
) -> Result(OperationContents, fluid_container.ContainerError) {
  use contents <- result.try(
    socket.container_contents(contents)
    |> result.map_error(fn(detail) {
      fluid_container.MalformedMessage("contents", detail)
    }),
  )
  use batch <- result.try(fluid_container.decode(contents, None))
  case batch {
    fluid_container.DecodedBatch(
      False,
      _,
      [fluid_container.ContainerMessage(kind, _, _)],
    ) -> decode_channel_message(kind)
    _ ->
      Error(fluid_container.UnsupportedMessage(
        "expected a singleton channel message",
      ))
  }
}

pub fn decode_channel_message(
  kind: fluid_container.MessageKind,
) -> Result(OperationContents, fluid_container.ContainerError) {
  case kind {
    fluid_container.ChannelOperation(route, payload) -> {
      use address <- result.try(fluid_container.route_key(route))
      use payload <- result.try(
        json.parse(json.to_string(payload), decode.dynamic)
        |> result.map_error(fn(_) {
          fluid_container.MalformedMessage("contents", "invalid JSON payload")
        }),
      )
      Ok(ChannelOperation(address, payload))
    }
    fluid_container.ChannelAttach(route, channel_type, snapshot) -> {
      use address <- result.try(fluid_container.route_key(route))
      use snapshot <- result.try(decode_attach_snapshot(channel_type, snapshot))
      Ok(AttachOperation(address, snapshot))
    }
    _ -> Error(fluid_container.UnsupportedMessage("expected a channel message"))
  }
}

pub fn decode_channel_message_with_context(
  kind: fluid_container.MessageKind,
  compressor: fluid_ids.Compressor,
  view_id: fluid_ids.StableId,
  source_context: String,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(OperationContents, fluid_container.ContainerError) {
  case kind {
    fluid_container.ChannelAttach(route, channel_type, snapshot) -> {
      use address <- result.try(fluid_container.route_key(route))
      use snapshot <- result.try(decode_attach_snapshot_with_context(
        channel_type,
        snapshot,
        compressor,
        view_id,
        source_context,
        sequence_number,
        minimum_sequence_number,
      ))
      Ok(AttachOperation(address, snapshot))
    }
    _ -> decode_channel_message(kind)
  }
}

fn routed_operation_decoder(
  operation_decoder: Decoder(operation),
) -> Decoder(#(String, operation)) {
  use contents <- decode.then(decode.dynamic)
  use operation <- decode.then(decode.at(
    ["contents", "contents", "content", "contents"],
    operation_decoder,
  ))
  case decode_operation_contents(contents) {
    Ok(ChannelOperation(address, _)) -> decode.success(#(address, operation))
    _ -> decode.failure(#("", operation), "routed channel operation")
  }
}

type AttachEntry {
  AttachBlob(contents: String)
  AttachTree(snapshot: Json)
}

fn attach_entries(
  snapshot: Json,
) -> Result(dict.Dict(String, AttachEntry), fluid_container.ContainerError) {
  use entries <- result.try(
    json.parse(
      json.to_string(snapshot),
      decode.field(
        "entries",
        decode.list({
          use path <- decode.field("path", decode.string)
          use mode <- decode.field("mode", decode.string)
          use kind <- decode.field("type", decode.string)
          use value <- decode.field("value", wire.json_value_decoder())
          decode.success(#(path, mode, kind, value))
        }),
        decode.success,
      ),
    )
    |> result.map_error(fn(_) {
      fluid_container.MalformedMessage("attach", "invalid snapshot entries")
    }),
  )
  list.try_fold(entries, dict.new(), fn(found, entry) {
    let #(path, mode, kind, value) = entry
    use _ <- result.try(case path != "" && !dict.has_key(found, path) {
      True -> Ok(Nil)
      False ->
        Error(fluid_container.MalformedMessage(
          "attach",
          "empty or duplicate entry path",
        ))
    })
    use value <- result.try(case kind, mode {
      "Tree", "040000" -> Ok(AttachTree(value))
      "Blob", "100644" ->
        json.parse(json.to_string(value), {
          use contents <- decode.field("contents", decode.string)
          use encoding <- decode.field("encoding", decode.string)
          case encoding {
            "utf-8" -> decode.success(contents)
            _ -> decode.failure("", "UTF-8 attach blob")
          }
        })
        |> result.map(AttachBlob)
        |> result.map_error(fn(_) {
          fluid_container.MalformedMessage("attach", "invalid UTF-8 blob")
        })
      _, _ ->
        Error(fluid_container.UnsupportedMessage("unsupported attach entry"))
    })
    Ok(dict.insert(found, path, value))
  })
}

fn attach_blob_contents(
  entries: dict.Dict(String, AttachEntry),
  path: String,
) -> Result(String, fluid_container.ContainerError) {
  case dict.get(entries, path) {
    Ok(AttachBlob(contents)) -> Ok(contents)
    _ ->
      Error(fluid_container.MalformedMessage("attach", "missing blob " <> path))
  }
}

fn attach_tree(
  entries: dict.Dict(String, AttachEntry),
  path: String,
) -> Result(Json, fluid_container.ContainerError) {
  case dict.get(entries, path) {
    Ok(AttachTree(snapshot)) -> Ok(snapshot)
    _ ->
      Error(fluid_container.MalformedMessage("attach", "missing tree " <> path))
  }
}

fn package_path_decoder() -> Decoder(List(String)) {
  decode.one_of(decode.list(decode.string), [
    {
      use raw <- decode.then(decode.string)
      case json.parse(raw, decode.list(decode.string)) {
        Ok(path) -> decode.success(path)
        Error(_) -> decode.failure([], "JSON package path")
      }
    },
  ])
}

pub fn decode_datastore_attach(
  contents: Json,
) -> Result(
  #(List(String), List(#(String, channel.Snapshot))),
  fluid_container.ContainerError,
) {
  decode_datastore_attach_context(contents, None)
}

pub fn decode_datastore_attach_with_context(
  contents: Json,
  compressor: fluid_ids.Compressor,
  view_id: fluid_ids.StableId,
  source_context: String,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(
  #(List(String), List(#(String, channel.Snapshot))),
  fluid_container.ContainerError,
) {
  decode_datastore_attach_context(
    contents,
    Some(AttachContext(
      compressor,
      view_id,
      source_context,
      sequence_number,
      minimum_sequence_number,
    )),
  )
}

type AttachContext {
  AttachContext(
    compressor: fluid_ids.Compressor,
    view_id: fluid_ids.StableId,
    source_context: String,
    sequence_number: Int,
    minimum_sequence_number: Int,
  )
}

fn decode_datastore_attach_context(
  contents: Json,
  context: Option(AttachContext),
) -> Result(
  #(List(String), List(#(String, channel.Snapshot))),
  fluid_container.ContainerError,
) {
  use #(kind, snapshot) <- result.try(
    json.parse(json.to_string(contents), {
      use kind <- decode.field("type", decode.string)
      use snapshot <- decode.field("snapshot", wire.json_value_decoder())
      decode.success(#(kind, snapshot))
    })
    |> result.map_error(fn(_) {
      fluid_container.MalformedMessage(
        "datastore attach",
        "missing datastore metadata",
      )
    }),
  )
  use entries <- result.try(attach_entries(snapshot))
  use _ <- result.try(case list.sort(dict.keys(entries), string.compare) {
    [".channels", ".component"] | [".channels", ".component", ".gcdata"] ->
      Ok(Nil)
    _ ->
      Error(fluid_container.UnsupportedMessage(
        "unsupported datastore attach snapshot",
      ))
  })
  use component <- result.try(attach_blob_contents(entries, ".component"))
  use package_path <- result.try(
    json.parse(component, {
      use package_path <- decode.field("pkg", package_path_decoder())
      use version <- decode.field("summaryFormatVersion", decode.int)
      use _root <- decode.field("isRootDataStore", decode.bool)
      case
        version == 2
        && list.last(package_path) == Ok(kind)
        && list.all(package_path, fn(part) { part != "" })
      {
        True -> decode.success(package_path)
        False -> decode.failure([], "version 2 datastore package")
      }
    })
    |> result.map_error(fn(_) {
      fluid_container.MalformedMessage(
        "datastore attach",
        "unsupported component metadata",
      )
    }),
  )
  use channels <- result.try(attach_tree(entries, ".channels"))
  use channels <- result.try(attach_entries(channels))
  use channels <- result.try(
    list.try_map(dict.to_list(channels), fn(entry) {
      use snapshot <- result.try(attach_tree(channels, entry.0))
      use channel_entries <- result.try(attach_entries(snapshot))
      use attributes <- result.try(attach_blob_contents(
        channel_entries,
        ".attributes",
      ))
      use kind <- result.try(
        json.parse(attributes, decode.at(["type"], decode.string))
        |> result.map_error(fn(_) {
          fluid_container.MalformedMessage(
            "datastore attach",
            "missing channel type",
          )
        }),
      )
      use snapshot <- result.try(decode_attach_snapshot_context(
        kind,
        snapshot,
        context,
      ))
      Ok(#(entry.0, snapshot))
    }),
  )
  Ok(#(package_path, channels))
}

pub fn decode_attach_snapshot(
  channel_type: String,
  snapshot: Json,
) -> Result(channel.Snapshot, fluid_container.ContainerError) {
  decode_attach_snapshot_context(channel_type, snapshot, None)
}

pub fn decode_attach_snapshot_with_context(
  channel_type: String,
  snapshot: Json,
  compressor: fluid_ids.Compressor,
  view_id: fluid_ids.StableId,
  source_context: String,
  sequence_number: Int,
  minimum_sequence_number: Int,
) -> Result(channel.Snapshot, fluid_container.ContainerError) {
  decode_attach_snapshot_context(
    channel_type,
    snapshot,
    Some(AttachContext(
      compressor,
      view_id,
      source_context,
      sequence_number,
      minimum_sequence_number,
    )),
  )
}

fn decode_attach_snapshot_context(
  channel_type: String,
  snapshot: Json,
  context: Option(AttachContext),
) -> Result(channel.Snapshot, fluid_container.ContainerError) {
  use kind <- result.try(
    channel.fluid_string_to_type(channel_type)
    |> result.replace_error(fluid_container.UnsupportedMessage(channel_type)),
  )
  use entries <- result.try(attach_entries(snapshot))
  let names = list.sort(dict.keys(entries), string.compare)
  use _ <- result.try(case kind, names {
    channel.MapChannel, _ -> Ok(Nil)
    channel.TreeChannel, [".attributes", ".gcdata", ".metadata", "indexes"] ->
      Ok(Nil)
    _, [".attributes", "header"] -> Ok(Nil)
    _, _ ->
      Error(fluid_container.UnsupportedMessage(
        "unsupported channel attach snapshot",
      ))
  })
  use attributes <- result.try(attach_blob_contents(entries, ".attributes"))
  use attributes <- result.try(
    json.parse(attributes, {
      use name <- decode.field("type", decode.string)
      use version <- decode.field("snapshotFormatVersion", decode.string)
      use package_version <- decode.field("packageVersion", decode.string)
      decode.success(#(name, version, package_version))
    })
    |> result.map_error(fn(_) {
      fluid_container.MalformedMessage("attach", "invalid channel attributes")
    }),
  )
  let expected = case kind {
    channel.TreeChannel -> #(channel_type, "0.0.0", "3.1.0")
    channel.MapChannel -> #(channel_type, "0.2", "3.1.0")
    _ -> #(channel_type, "1", "1")
  }
  use _ <- result.try(case attributes == expected {
    True -> Ok(Nil)
    False ->
      Error(fluid_container.UnsupportedMessage("unsupported channel attributes"))
  })
  case kind, context {
    channel.TreeChannel,
      Some(AttachContext(
        compressor,
        view_id,
        source_context,
        sequence_number,
        minimum_sequence_number,
      ))
    -> {
      use summary <- result.try(attach_tree_summary(entries, source_context))
      use data <- result.try(
        tree_summary_codec.decode_attach(
          summary,
          None,
          fluid_ids.local_session(compressor),
          codec.DecodeContext(codec.Fluid310, compressor),
        )
        |> result.map_error(fn(error) {
          fluid_container.MalformedMessage("tree attach", string.inspect(error))
        }),
      )
      tree_summary.from_wire(
        data,
        view_id,
        compressor,
        sequence_number,
        minimum_sequence_number,
      )
      |> result.map(channel.TreeSnapshot)
      |> result.map_error(fn(error) {
        fluid_container.MalformedMessage("tree attach", string.inspect(error))
      })
    }
    channel.TreeChannel, None ->
      Error(fluid_container.UnsupportedMessage(
        "tree attach requires document context",
      ))
    _, _ -> decode_non_tree_attach(kind, attributes.1, entries)
  }
}

fn attach_tree_summary(
  entries: dict.Dict(String, AttachEntry),
  source_context: String,
) -> Result(fluid_summary.SummaryEntry, fluid_container.ContainerError) {
  use values <- result.try(
    [".metadata", "indexes"]
    |> list.try_map(fn(path) {
      use entry <- result.try(
        dict.get(entries, path)
        |> result.map_error(fn(_) {
          fluid_container.MalformedMessage(
            "tree attach",
            "missing summary entry " <> path,
          )
        }),
      )
      attach_entry_summary(entry, source_context)
      |> result.map(fn(value) { #(path, value) })
    }),
  )
  Ok(fluid_summary.SummaryTree(values))
}

fn attach_entry_summary(
  entry: AttachEntry,
  source_context: String,
) -> Result(fluid_summary.SummaryEntry, fluid_container.ContainerError) {
  case entry {
    AttachBlob(contents) -> {
      let contents = case json.parse(contents, wire.json_value_decoder()) {
        Error(_) -> Ok(contents)
        Ok(value) ->
          handle.bind_serialized_references(value, source_context)
          |> result.map(json.to_string)
          |> result.map_error(fn(error) {
            fluid_container.InvalidRoute(
              "tree attach handle",
              string.inspect(error),
            )
          })
      }
      use contents <- result.try(contents)
      Ok(fluid_summary.SummaryBlob(<<contents:utf8>>))
    }
    AttachTree(snapshot) -> {
      use entries <- result.try(attach_entries(snapshot))
      use values <- result.try(
        dict.to_list(entries)
        |> list.try_map(fn(entry) {
          attach_entry_summary(entry.1, source_context)
          |> result.map(fn(value) { #(entry.0, value) })
        }),
      )
      Ok(fluid_summary.SummaryTree(values))
    }
  }
}

fn decode_non_tree_attach(
  kind: channel.ChannelType,
  version: String,
  entries: dict.Dict(String, AttachEntry),
) -> Result(channel.Snapshot, fluid_container.ContainerError) {
  use header <- result.try(attach_blob_contents(entries, "header"))
  let decoded = case kind {
    channel.MapChannel ->
      decode_map_attach(entries, header)
      |> result.map(channel.MapSnapshot)
    _ ->
      case channel.snapshot_decoder_version(kind, version) {
        Ok(decoder) ->
          json.parse(header, decoder) |> result.map_error(string.inspect)
        Error(error) -> Error(string.inspect(error))
      }
  }
  decoded
  |> result.map_error(fn(detail) {
    fluid_container.MalformedMessage("attach", detail)
  })
}

fn decode_map_attach(
  blobs: dict.Dict(String, AttachEntry),
  header: String,
) -> Result(List(#(String, Json)), String) {
  use #(names, _) <- result.try(decode_map_header_parts(header))
  let metadata = case dict.has_key(blobs, ".gcdata") {
    True -> [".gcdata"]
    False -> []
  }
  use _ <- result.try(case metadata {
    [] -> Ok(Nil)
    _ -> {
      use gc <- result.try(
        attach_blob_contents(blobs, ".gcdata")
        |> result.map_error(string.inspect),
      )
      json.parse(gc, {
        use nodes <- decode.field(
          "gcNodes",
          decode.dict(decode.string, decode.list(decode.string)),
        )
        decode.success(nodes)
      })
      |> result.replace(Nil)
      |> result.map_error(fn(_) { "invalid SharedMap attach GC metadata" })
    }
  })
  use _ <- result.try(
    case
      list.sort(dict.keys(blobs), string.compare)
      == list.sort(
        list.append([".attributes", "header", ..names], metadata),
        string.compare,
      )
    {
      True -> Ok(Nil)
      False -> Error("SharedMap blob references do not match its snapshot")
    },
  )
  use external <- result.try(
    list.try_map(names, fn(name) {
      attach_blob_contents(blobs, name)
      |> result.map(fn(raw) { #(name, raw) })
      |> result.map_error(string.inspect)
    }),
  )
  decode_map_snapshot(header, external)
}
