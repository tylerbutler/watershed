@target(erlang)
import gleam/dynamic/decode
@target(erlang)
import gleam/erlang/process
@target(erlang)
import gleam/json
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{None, Some}
@target(erlang)
import test_support/expect
@target(erlang)
import watershed/counter_kernel
@target(erlang)
import watershed/lww_map_kernel
@target(erlang)
import watershed/map_kernel
@target(erlang)
import watershed/schema
@target(erlang)
import watershed/sluice
@target(erlang)
import watershed_beam

@target(erlang)
pub fn resolve_root_after_close_returns_error_test() -> Nil {
  let assert Ok(server) =
    sluice.start(tenant: "default", document: "beam-closed-root")
  let assert Ok(document) = sluice.connect(server, "reader")
  watershed_beam.close(document)
  let assert Error(_) = watershed_beam.resolve_root(document)
  Nil
}

@target(erlang)
pub fn map_subscription_stop_keeps_queued_messages_and_rebind_is_independent_test() -> Nil {
  let assert Ok(server) =
    sluice.start(tenant: "default", document: "beam-map-subscriptions")
  let assert Ok(document) = sluice.connect(server, "writer")
  sluice.settle(server)
  let map = watershed_beam.root(document)
  let legacy = watershed_beam.subscribe(map)
  let assert Ok(#(stopped, stop)) = watershed_beam.subscribe_cancellable(map)
  let assert Ok(#(active, active_token)) =
    watershed_beam.subscribe_cancellable(map)
  watershed_beam.set(map, "queued", json.int(1))
  // The last legacy callback confirms that the earlier messages are queued.
  process.receive(legacy, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged("queued", None, Some(json.int(1)), True)),
  )
  watershed_beam.unsubscribe(stop)
  process.receive(stopped, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged("queued", None, Some(json.int(1)), True)),
  )
  process.receive(active, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged("queued", None, Some(json.int(1)), True)),
  )
  let assert Ok(#(rebound, rebound_token)) =
    watershed_beam.subscribe_cancellable(map)
  watershed_beam.unsubscribe(stop)
  watershed_beam.set(map, "after", json.int(2))
  sluice.settle(server)
  process.receive(stopped, 0) |> expect.to_equal(Error(Nil))
  process.receive(rebound, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged("after", None, Some(json.int(2)), True)),
  )
  list.each([active, legacy], fn(events) {
    process.receive(events, 1000)
    |> expect.to_equal(
      Ok(map_kernel.ValueChanged("after", None, Some(json.int(2)), True)),
    )
    process.receive(events, 0) |> expect.to_equal(Error(Nil))
  })
  watershed_beam.unsubscribe(active_token)
  watershed_beam.unsubscribe(rebound_token)
  watershed_beam.close(document)
}

@target(erlang)
type Fields

@target(erlang)
pub fn typed_map_and_field_subscriptions_cancel_independently_test() -> Nil {
  let assert Ok(server) =
    sluice.start(tenant: "default", document: "beam-typed-subscriptions")
  let assert Ok(document) = sluice.connect(server, "writer")
  sluice.settle(server)
  let map = watershed_beam.root(document)
  let queued = watershed_beam.subscribe(map)
  let typed: watershed_beam.TypedMap(Fields) = watershed_beam.typed(map)
  let field = schema.field("score", json.int, decode.int)
  let assert Ok(#(whole_map, map_token)) =
    watershed_beam.subscribe_typed_cancellable(typed)
  let assert Ok(#(changes, field_token)) =
    watershed_beam.subscribe_field_cancellable(typed, field)
  watershed_beam.set(map, "unrelated", json.int(99))
  watershed_beam.set_field(typed, field, 7)
  process.receive(queued, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged("unrelated", None, Some(json.int(99)), True)),
  )
  process.receive(queued, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged("score", None, Some(json.int(7)), True)),
  )
  watershed_beam.unsubscribe(map_token)
  process.receive(whole_map, 1000) |> expect.to_be_ok()
  process.receive(whole_map, 1000) |> expect.to_be_ok()
  process.receive(changes, 1000)
  |> expect.to_equal(Ok(schema.FieldChange(Ok(Some(7)), Ok(None), True)))
  watershed_beam.set_field(typed, field, 8)
  process.receive(queued, 1000)
  |> expect.to_equal(
    Ok(map_kernel.ValueChanged(
      "score",
      Some(json.int(7)),
      Some(json.int(8)),
      True,
    )),
  )
  watershed_beam.unsubscribe(field_token)
  process.receive(changes, 1000)
  |> expect.to_equal(Ok(schema.FieldChange(Ok(Some(8)), Ok(Some(7)), True)))
  watershed_beam.set_field(typed, field, 9)
  sluice.settle(server)
  process.receive(changes, 0) |> expect.to_equal(Error(Nil))
  process.receive(whole_map, 0) |> expect.to_equal(Error(Nil))
  watershed_beam.close(document)
}

@target(erlang)
pub fn dds_subscriptions_keep_narrow_events_and_other_channels_active_test() -> Nil {
  let assert Ok(server) =
    sluice.start(tenant: "default", document: "beam-dds-subscriptions")
  let assert Ok(document) = sluice.connect(server, "writer")
  sluice.settle(server)
  let assert Ok(counter) = watershed_beam.create_counter(document)
  let assert Ok(map) = watershed_beam.create_lww_map(document)
  let assert Ok(#(counts, counter_token)) =
    watershed_beam.subscribe_counter_cancellable(counter)
  let assert Ok(#(changes, map_token)) =
    watershed_beam.subscribe_lww_map_cancellable(map)
  watershed_beam.increment(counter, 3)
  watershed_beam.lww_map_set(map, "status", "ready")
  |> expect.to_equal(Ok(Nil))
  process.receive(changes, 1000)
  |> expect.to_equal(
    Ok(lww_map_kernel.ValueChanged("status", None, Some("ready"))),
  )
  watershed_beam.unsubscribe(counter_token)
  process.receive(counts, 1000)
  |> expect.to_equal(Ok(counter_kernel.Incremented(3, 3)))
  watershed_beam.increment(counter, 2)
  watershed_beam.lww_map_set(map, "status", "done")
  |> expect.to_equal(Ok(Nil))
  sluice.settle(server)
  process.receive(counts, 0) |> expect.to_equal(Error(Nil))
  process.receive(changes, 1000)
  |> expect.to_equal(
    Ok(lww_map_kernel.ValueChanged("status", Some("ready"), Some("done"))),
  )
  watershed_beam.unsubscribe(map_token)
  watershed_beam.close(document)
}

@target(erlang)
pub fn subscription_tokens_do_not_cross_cancel_documents_test() -> Nil {
  let assert Ok(server) =
    sluice.start(tenant: "default", document: "beam-subscription-ownership")
  let assert Ok(a) = sluice.connect(server, "a")
  let assert Ok(b) = sluice.connect(server, "b")
  sluice.settle(server)
  let assert Ok(#(events_a, token_a)) =
    watershed_beam.subscribe_cancellable(watershed_beam.root(a))
  let assert Ok(#(events_b, token_b)) =
    watershed_beam.subscribe_cancellable(watershed_beam.root(b))
  watershed_beam.unsubscribe(token_a)
  watershed_beam.set(watershed_beam.root(b), "kept", json.int(1))
  sluice.settle(server)
  process.receive(events_a, 0) |> expect.to_equal(Error(Nil))
  process.receive(events_b, 1000) |> expect.to_be_ok()
  watershed_beam.close(a)
  watershed_beam.unsubscribe(token_a)
  watershed_beam.unsubscribe(token_b)
  watershed_beam.close(b)
}

@target(erlang)
pub fn channel_registration_and_unsubscribe_are_safe_during_close_test() -> Nil {
  list.each(list.repeat(Nil, 8), fn(_) {
    let assert Ok(server) =
      sluice.start(tenant: "default", document: "beam-close-subscriptions")
    let assert Ok(document) = sluice.connect(server, "writer")
    sluice.settle(server)
    let map = watershed_beam.root(document)
    let assert Ok(#(_, token)) = watershed_beam.subscribe_cancellable(map)
    let closed = process.new_subject()
    process.spawn(fn() {
      watershed_beam.close(document)
      process.send(closed, Nil)
    })
    case watershed_beam.subscribe_cancellable(map) {
      Ok(#(_, concurrent_token)) -> watershed_beam.unsubscribe(concurrent_token)
      Error(_) -> Nil
    }
    watershed_beam.unsubscribe(token)
    process.receive(closed, 1000) |> expect.to_equal(Ok(Nil))
    let assert Error(_) = watershed_beam.subscribe_cancellable(map)
    watershed_beam.unsubscribe(token)
  })
}
