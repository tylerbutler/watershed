//// Bounded volatile State assembly. Transport admission supplies the scope.
//// This module grants no durable checkpoint or authentication authority.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/result
import watershed/crdt_wire.{type Chunk}
import watershed/p2p.{type P2pError}
import watershed/sha256

pub const max_reserved_bytes = 33_554_432

pub const max_relay_chunks = 4096

pub const transfer_timeout = 30_000

pub const paced_queue_bytes = 131_072

pub type Mode {
  DocumentTransfers
  RelayPublications
}

pub type Scope {
  Scope(room: String, from: String, session: String, generation: Int)
}

pub type Progress {
  Incomplete
  Complete(payload: String)
  Duplicate
}

pub opaque type Outgoing {
  Outgoing(
    room: String,
    from: String,
    session: String,
    payload: String,
    metadata: Chunk,
  )
}

pub opaque type PreparedOutgoing {
  PreparedOutgoing(source: Outgoing, bytes: BitArray)
}

pub fn outgoing(
  room: String,
  from: String,
  session: String,
  payload: String,
  id: String,
  checksum: String,
) -> Result(Outgoing, P2pError) {
  let total = bit_array.byte_size(bit_array.from_string(payload))
  let width = 16_384
  let count = { total + width - 1 } / width
  case total > 0 && total <= crdt_wire.max_transfer_bytes && count <= 1024 {
    False ->
      Error(p2p.InvalidEnvelope(from, "outgoing state exceeds transfer limits"))
    True ->
      Ok(Outgoing(
        room,
        from,
        session,
        payload,
        crdt_wire.Chunk(id, 0, count, total, width, checksum, ""),
      ))
  }
}

pub fn outgoing_total(source: Outgoing) -> Int {
  source.metadata.total_bytes
}

pub fn outgoing_count(source: Outgoing) -> Int {
  source.metadata.total_chunks
}

pub fn outgoing_id(source: Outgoing) -> String {
  source.metadata.transfer_id
}

pub fn prepare_outgoing(source: Outgoing) -> PreparedOutgoing {
  PreparedOutgoing(source, bit_array.from_string(source.payload))
}

pub fn outgoing_envelope(
  prepared: PreparedOutgoing,
  index: Int,
) -> Result(String, P2pError) {
  let source = prepared.source
  let metadata = source.metadata
  use _ <- result.try(case index >= 0 && index < metadata.total_chunks {
    True -> Ok(Nil)
    False ->
      Error(p2p.InvalidEnvelope(
        source.from,
        "outgoing chunk index is outside transfer",
      ))
  })
  use bytes <- result.try(
    bit_array.slice(
      prepared.bytes,
      index * metadata.chunk_bytes,
      int.min(
        metadata.chunk_bytes,
        metadata.total_bytes - index * metadata.chunk_bytes,
      ),
    )
    |> result.replace_error(p2p.InvalidEnvelope(
      source.from,
      "outgoing chunk slice is invalid",
    )),
  )
  let chunk =
    crdt_wire.Chunk(
      ..metadata,
      index: index,
      data: bit_array.base64_encode(bytes, True),
    )
  crdt_wire.envelope_to_string(crdt_wire.Envelope(
    source.room,
    source.from,
    source.session,
    crdt_wire.StateChunk(chunk),
  ))
}

pub opaque type Pool {
  Pool(mode: Mode, transfers: Dict(Scope, Assembly), completed: List(Completed))
}

type Assembly {
  Assembly(
    metadata: Chunk,
    started: Int,
    received: Dict(Int, BitArray),
    received_bytes: Int,
    binding: Binding,
  )
}

type Completed {
  Completed(
    scope: Scope,
    metadata: Chunk,
    checksums: Dict(Int, String),
    binding: Binding,
  )
}

type Binding {
  Unordered
  DeliveryOrder(Int)
  PublicationEpoch(Int)
}

pub fn new(mode: Mode) -> Pool {
  Pool(mode, dict.new(), [])
}

pub fn split(
  payload: String,
  transfer_id: String,
  width: Int,
) -> Result(List(Chunk), P2pError) {
  let bytes = bit_array.from_string(payload)
  let total = bit_array.byte_size(bytes)
  use _ <- result.try(
    case width > 0 && width <= crdt_wire.max_chunk_bytes && total > 0 {
      True -> Ok(Nil)
      False ->
        Error(p2p.InvalidEnvelope(
          "local",
          "invalid state transfer width or payload",
        ))
    },
  )
  let count = { total + width - 1 } / width
  use _ <- result.try(
    case count <= 1024 && total <= crdt_wire.max_transfer_bytes {
      True -> Ok(Nil)
      False ->
        Error(p2p.InvalidEnvelope(
          "local",
          "state transfer exceeds byte or chunk count limit",
        ))
    },
  )
  let checksum = sha256.hex(payload)
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) { index })
  |> list.try_map(fn(index) {
    use piece <- result.try(
      bit_array.slice(
        bytes,
        index * width,
        int.min(width, total - index * width),
      )
      |> result.replace_error(p2p.InvalidEnvelope(
        "local",
        "state transfer slice is invalid",
      )),
    )
    Ok(crdt_wire.Chunk(
      transfer_id,
      index,
      count,
      total,
      width,
      checksum,
      bit_array.base64_encode(piece, True),
    ))
  })
}

pub fn reservations(pool: Pool) -> #(Int, Int, Int) {
  list.fold(dict.values(pool.transfers), #(0, 0, 0), fn(acc, assembly) {
    #(
      acc.0 + 1,
      acc.1 + assembly.metadata.total_bytes,
      acc.2 + assembly.metadata.total_chunks,
    )
  })
}

pub fn framed_chunks(
  envelope: crdt_wire.Envelope,
  payload: String,
  transfer_id: String,
  maximum: Int,
  width: Int,
) -> Result(List(String), P2pError) {
  use chunks <- result.try(split(payload, transfer_id, width))
  use frames <- result.try(
    list.try_map(chunks, fn(chunk) {
      crdt_wire.envelope_to_string(
        crdt_wire.Envelope(..envelope, message: crdt_wire.StateChunk(chunk)),
      )
    }),
  )
  case
    list.all(frames, fn(frame) {
      bit_array.byte_size(bit_array.from_string(frame)) <= maximum
    })
  {
    True -> Ok(frames)
    False ->
      case width > 1 {
        True ->
          framed_chunks(envelope, payload, transfer_id, maximum, width / 2)
        False ->
          Error(p2p.InvalidEnvelope(
            envelope.from,
            "state chunk metadata exceeds the connection limit",
          ))
      }
  }
}

pub fn release(pool: Pool, scope: Scope) -> Pool {
  Pool(
    ..pool,
    transfers: dict.delete(pool.transfers, scope),
    completed: list.filter(pool.completed, fn(entry) { entry.scope != scope }),
  )
}

pub fn expire(pool: Pool, now: Int) -> #(Pool, List(Scope)) {
  list.fold(dict.to_list(pool.transfers), #(pool, []), fn(acc, entry) {
    let #(scope, assembly) = entry
    case now - assembly.started >= transfer_timeout {
      True -> #(release(acc.0, scope), [scope, ..acc.1])
      False -> acc
    }
  })
}

pub fn next_expiry(pool: Pool) -> Option(Int) {
  let first =
    dict.values(pool.transfers)
    |> list.map(fn(assembly) { assembly.started + transfer_timeout })
    |> list.sort(int.compare)
    |> list.first
  case first {
    Ok(value) -> option.Some(value)
    Error(_) -> option.None
  }
}

pub fn accept(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
  now: Int,
) -> #(Pool, Result(Progress, P2pError)) {
  accept_scoped(pool, scope, chunk, now, Unordered)
}

/// Bind live and cached chunks to one logical delivery order.
pub fn accept_ordered(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
  now: Int,
  order: Int,
) -> #(Pool, Result(Progress, P2pError)) {
  accept_scoped(pool, scope, chunk, now, DeliveryOrder(order))
}

/// Bind volatile chunks to the frozen checkpoint epoch.
pub fn accept_publication(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
  now: Int,
  epoch: Int,
) -> #(Pool, Result(Progress, P2pError)) {
  accept_scoped(pool, scope, chunk, now, PublicationEpoch(epoch))
}

/// Verify a cached unordered transfer without admitting a new assembly.
/// A cache miss grants no publication or recovery authority.
pub fn completed_duplicate(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
) -> Result(Bool, P2pError) {
  use bytes <- result.try(crdt_wire.validate_chunk(chunk, scope.from))
  duplicate(pool, scope, chunk, bytes, Unordered)
}

/// Return the epoch of an exact cached publication chunk.
/// A cache miss grants no durable ownership or proof.
pub fn completed_publication(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
) -> Result(Option(Int), P2pError) {
  use bytes <- result.try(crdt_wire.validate_chunk(chunk, scope.from))
  case find_completed(pool, scope, chunk.transfer_id) {
    Error(_) -> Ok(option.None)
    Ok(entry) ->
      case entry.binding {
        PublicationEpoch(epoch) -> {
          use _ <- result.try(validate_completed(entry, scope, chunk, bytes))
          Ok(option.Some(epoch))
        }
        _ ->
          Error(p2p.InvalidEnvelope(
            scope.from,
            "completed state transfer is not a checkpoint publication",
          ))
      }
  }
}

fn find_completed(
  pool: Pool,
  scope: Scope,
  id: String,
) -> Result(Completed, Nil) {
  list.find(pool.completed, fn(entry) {
    entry.scope == scope && entry.metadata.transfer_id == id
  })
}

fn validate_completed(
  entry: Completed,
  scope: Scope,
  chunk: Chunk,
  bytes: BitArray,
) -> Result(Nil, P2pError) {
  case
    same_metadata(entry.metadata, chunk)
    && dict.get(entry.checksums, chunk.index) == Ok(chunk_checksum(bytes))
  {
    True -> Ok(Nil)
    False ->
      Error(p2p.InvalidEnvelope(
        scope.from,
        "completed state transfer bytes or metadata changed",
      ))
  }
}

fn duplicate(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
  bytes: BitArray,
  binding: Binding,
) -> Result(Bool, P2pError) {
  case find_completed(pool, scope, chunk.transfer_id) {
    Error(_) -> Ok(False)
    Ok(entry) ->
      case entry.binding == binding {
        True -> {
          use _ <- result.try(validate_completed(entry, scope, chunk, bytes))
          Ok(True)
        }
        False ->
          Error(p2p.InvalidEnvelope(
            scope.from,
            "completed state transfer bytes, metadata, or delivery order changed",
          ))
      }
  }
}

fn accept_scoped(
  pool: Pool,
  scope: Scope,
  chunk: Chunk,
  now: Int,
  binding: Binding,
) -> #(Pool, Result(Progress, P2pError)) {
  case crdt_wire.validate_chunk(chunk, scope.from) {
    Error(error) -> #(release(pool, scope), Error(error))
    Ok(bytes) ->
      case duplicate(pool, scope, chunk, bytes, binding) {
        Ok(True) -> #(pool, Ok(Duplicate))
        Error(error) -> #(release(pool, scope), Error(error))
        Ok(False) ->
          case dict.get(pool.transfers, scope) {
            Ok(assembly) ->
              case now - assembly.started >= transfer_timeout {
                True -> fail(pool, scope, "state transfer expired")
                False ->
                  case
                    same_metadata(assembly.metadata, chunk)
                    && assembly.binding == binding
                  {
                    False ->
                      fail(
                        pool,
                        scope,
                        "state transfer metadata or order changed",
                      )
                    True -> insert(pool, scope, assembly, chunk.index, bytes)
                  }
              }
            Error(_) ->
              case admits(pool, scope, chunk) {
                False -> #(
                  pool,
                  Error(p2p.InvalidEnvelope(
                    scope.from,
                    "state transfer reservation limit reached",
                  )),
                )
                True ->
                  insert(
                    reserve_metadata(pool, chunk.total_chunks),
                    scope,
                    Assembly(chunk, now, dict.new(), 0, binding),
                    chunk.index,
                    bytes,
                  )
              }
          }
      }
  }
}

fn metadata_limit(mode: Mode) -> Int {
  case mode {
    DocumentTransfers -> 2048
    RelayPublications -> max_relay_chunks
  }
}

// Only volatile fingerprints can yield metadata space to a new assembly.
fn reserve_metadata(pool: Pool, count: Int) -> Pool {
  let #(_, _, active) = reservations(pool)
  let available = metadata_limit(pool.mode) - active - count
  let #(kept, _) =
    list.fold(pool.completed, #([], available), fn(acc, entry) {
      case entry.metadata.total_chunks <= acc.1 {
        True -> #([entry, ..acc.0], acc.1 - entry.metadata.total_chunks)
        False -> acc
      }
    })
  Pool(..pool, completed: list.reverse(kept))
}

fn chunk_checksum(bytes: BitArray) -> String {
  sha256.hex(bit_array.base64_encode(bytes, True))
}

fn admits(pool: Pool, scope: Scope, chunk: Chunk) -> Bool {
  let #(count, bytes, records) = reservations(pool)
  let scopes = dict.keys(pool.transfers)
  let unique_peer =
    !list.any(scopes, fn(active) {
      active.room == scope.room
      && active.from == scope.from
      && active.session == scope.session
    })
  let capacity = case pool.mode {
    DocumentTransfers -> count < 2 && records + chunk.total_chunks <= 2048
    RelayPublications ->
      records + chunk.total_chunks <= max_relay_chunks
      && !list.any(scopes, fn(active) { active.room == scope.room })
  }
  unique_peer && capacity && bytes + chunk.total_bytes <= max_reserved_bytes
}

fn same_metadata(left: Chunk, right: Chunk) -> Bool {
  left.transfer_id == right.transfer_id
  && left.total_chunks == right.total_chunks
  && left.total_bytes == right.total_bytes
  && left.chunk_bytes == right.chunk_bytes
  && left.sha256 == right.sha256
}

fn insert(
  pool: Pool,
  scope: Scope,
  assembly: Assembly,
  index: Int,
  bytes: BitArray,
) -> #(Pool, Result(Progress, P2pError)) {
  case dict.get(assembly.received, index) {
    Ok(existing) ->
      case existing == bytes {
        True -> #(pool, Ok(Incomplete))
        False ->
          fail(pool, scope, "state transfer duplicate has conflicting bytes")
      }
    Error(_) -> {
      let assembly =
        Assembly(
          ..assembly,
          received: dict.insert(assembly.received, index, bytes),
          received_bytes: assembly.received_bytes + bit_array.byte_size(bytes),
        )
      let pool =
        Pool(..pool, transfers: dict.insert(pool.transfers, scope, assembly))
      case dict.size(assembly.received) == assembly.metadata.total_chunks {
        False -> #(pool, Ok(Incomplete))
        True -> {
          let pieces =
            dict.to_list(assembly.received)
            |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
            |> list.map(fn(piece) { piece.1 })
          let bytes = bit_array.concat(pieces)
          let outcome = verify(assembly, bytes, scope.from)
          let pool = case outcome {
            Ok(Complete(_)) ->
              Pool(
                ..pool,
                transfers: dict.delete(pool.transfers, scope),
                completed: [
                  Completed(
                    scope,
                    crdt_wire.Chunk(..assembly.metadata, index: 0, data: ""),
                    dict.map_values(assembly.received, fn(_, bytes) {
                      chunk_checksum(bytes)
                    }),
                    assembly.binding,
                  ),
                  ..pool.completed
                ],
              )
            _ -> release(pool, scope)
          }
          #(pool, outcome)
        }
      }
    }
  }
}

fn verify(
  assembly: Assembly,
  bytes: BitArray,
  from: String,
) -> Result(Progress, P2pError) {
  use _ <- result.try(
    case bit_array.byte_size(bytes) == assembly.metadata.total_bytes {
      True -> Ok(Nil)
      False ->
        Error(p2p.InvalidEnvelope(
          from,
          "state transfer byte total does not match",
        ))
    },
  )
  use payload <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(p2p.InvalidEnvelope(
      from,
      "state transfer is not UTF-8",
    )),
  )
  use _ <- result.try(case bit_array.from_string(payload) == bytes {
    True -> Ok(Nil)
    False ->
      Error(p2p.InvalidEnvelope(from, "state transfer is not lossless UTF-8"))
  })
  case sha256.hex(payload) == assembly.metadata.sha256 {
    True -> Ok(Complete(payload))
    False ->
      Error(p2p.InvalidEnvelope(from, "state transfer checksum does not match"))
  }
}

fn fail(
  pool: Pool,
  scope: Scope,
  detail: String,
) -> #(Pool, Result(Progress, P2pError)) {
  #(release(pool, scope), Error(p2p.InvalidEnvelope(scope.from, detail)))
}
