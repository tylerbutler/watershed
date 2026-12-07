//// Ordered socket output. The writer shares payload reservations across readers.

@target(javascript)
import watershed/crdt_relay.{type Egress}

@target(javascript)
pub type Writer

@target(javascript)
@external(javascript, "./crdt_relay_egress_ffi.mjs", "newWriter")
pub fn new(
  send: fn(Int, String) -> Bool,
  queued: fn(Int) -> Result(Int, String),
  close: fn(Int, String) -> Nil,
  now: fn() -> Int,
  schedule: fn(fn() -> Nil, Int) -> fn() -> Nil,
  max_buffered: Int,
) -> Writer

@target(javascript)
@external(javascript, "./crdt_relay_egress_ffi.mjs", "enqueue")
pub fn enqueue(writer: Writer, actions: List(Egress)) -> Nil

@target(javascript)
@external(javascript, "./crdt_relay_egress_ffi.mjs", "remove")
pub fn remove(writer: Writer, connection: Int) -> Nil

@target(javascript)
@external(javascript, "./crdt_relay_egress_ffi.mjs", "stop")
pub fn stop(writer: Writer) -> Nil
