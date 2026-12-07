import gleam/json
import test_support/expect
@target(javascript)
import watershed as api
@target(erlang)
import watershed/sluice as driver
@target(javascript)
import watershed/sluice_js as driver
@target(javascript)
import watershed/transport_js
@target(erlang)
import watershed_beam as api

@target(erlang)
import gleam/erlang/process

@target(javascript)
fn start() -> driver.Sluice {
  driver.start(tenant: "default", document: "lifecycle-close")
}

@target(erlang)
fn start() -> driver.Sluice {
  driver.start(tenant: "default", document: "lifecycle-close")
  |> expect.to_be_ok()
}

@target(javascript)
fn connect(sluice: driver.Sluice, user: String) -> api.Document(root) {
  driver.connect(sluice, user)
}

@target(erlang)
fn connect(sluice: driver.Sluice, user: String) -> api.Document(root) {
  driver.connect(sluice, user) |> expect.to_be_ok()
}

@target(javascript)
fn close_and_wait(document: api.Document(root)) -> Nil {
  api.close(document)
}

@target(erlang)
fn close_and_wait(document: api.Document(root)) -> Nil {
  let owner =
    api.runtime_subject(document) |> process.subject_owner |> expect.to_be_ok()
  let monitor = process.monitor(owner)
  api.close(document)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> expect.to_equal(Ok(Nil))
  process.demonitor_process(monitor)
}

pub fn transport_close_removes_membership_before_the_next_consensus_test() -> Nil {
  let sluice = start()
  let author = connect(sluice, "author")
  let peer = connect(sluice, "peer")
  let departing = connect(sluice, "departing")
  driver.settle(sluice)
  let pact = api.create_pact_map(author) |> expect.to_be_ok()
  api.set(api.root(author), "pact", api.pact_map_handle_of(pact))
  driver.settle(sluice)
  let handle = api.get(api.root(peer), "pact") |> expect.to_be_ok()
  let peer_pact = api.resolve_pact_map(peer, handle) |> expect.to_be_ok()
  close_and_wait(departing)
  driver.settle(sluice)
  api.pact_map_set(pact, "value", json.int(7))
  driver.settle(sluice)
  api.pact_map_get(peer_pact, "value") |> expect.to_equal(Ok(json.int(7)))
  api.close(author)
  api.close(peer)
}

@target(javascript)
pub fn one_logical_turn_defers_new_due_work_and_honors_cancellation_test() -> Nil {
  let sluice = start()
  let scheduler = driver.scheduler(sluice)
  let calls = transport_js.new_cell([])
  let cancelled = transport_js.new_cell(fn() { Nil })
  let _ =
    scheduler.schedule(
      fn() {
        transport_js.set_cell(calls, ["first"])
        transport_js.get_cell(cancelled)()
        let _ =
          scheduler.schedule(
            fn() { transport_js.set_cell(calls, ["replacement", "first"]) },
            0,
          )
        Nil
      },
      -1,
    )
  let cancel =
    scheduler.schedule(fn() { transport_js.set_cell(calls, ["cancelled"]) }, 0)
  transport_js.set_cell(cancelled, cancel)
  driver.advance(sluice, 0)
  transport_js.get_cell(calls) |> expect.to_equal(["first"])
  driver.advance(sluice, 0)
  transport_js.get_cell(calls) |> expect.to_equal(["replacement", "first"])
}
