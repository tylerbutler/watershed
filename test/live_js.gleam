//// Live integration suite for the **JavaScript** runtime, against a floodgate
//// dev server. The erlang runtime has had `integration_test.gleam` since M3;
//// this is the JS counterpart, and until it existed the JS runtime had never
//// once been run against a real server outside of an example.
////
//// That gap is what let the reconnect catch-up stall ship: `sluice_js` fakes
//// the socket, and the sluice used to push a frame no real server sends, so
//// every reconnect test passed while the live path wedged forever.
////
//// ```sh
//// just integration-up
//// just integration-run-js
//// ```
////
//// This suite requires a live server and a WebSocket global. It runs as a
//// separate `main` that exits 0 or 1, driven by `smoke/run.mjs`. That harness
//// supplies the WebSocket global that the Phoenix client needs.
////
//// Every scenario builds a **fresh document with fresh clients**. A wedged
//// client stays wedged, so sharing one across scenarios would make everything
//// after the first failure fail too, whatever its own cause.

@target(javascript)
import envoy
@target(javascript)
import gleam/bool
@target(javascript)
import gleam/int
@target(javascript)
import gleam/javascript/promise.{type Promise}
@target(javascript)
import gleam/json
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{type Option, None, Some}
@target(javascript)
import gleam/string

@target(javascript)
import watershed.{type Document, type SharedMap, WatershedConfig}

@target(javascript)
const url = "ws://127.0.0.1:4000/socket/websocket?vsn=2.0.0"

@target(javascript)
const tenant = "dev-tenant"

@target(javascript)
const secret = "levee-dev-secret-change-in-production"

@target(javascript)
/// How long a socket teardown is given before the scenario treats the client as
/// genuinely offline. `force_reconnect` and `go_offline` return immediately, so
/// without this pause a peer's edit races the teardown and may be delivered
/// live — which would leave nothing to catch up on and silently void the test.
const teardown_milliseconds = 800

@target(javascript)
@external(javascript, "./live_js_ffi.mjs", "sleep")
fn sleep(milliseconds: Int) -> Promise(Nil)

@target(javascript)
@external(javascript, "./live_js_ffi.mjs", "log")
fn log(message: String) -> Nil

@target(javascript)
@external(javascript, "./live_js_ffi.mjs", "exit")
fn exit(code: Int) -> Nil

@target(javascript)
pub fn main() -> Nil {
  case envoy.get("WATERSHED_INTEGRATION") {
    Ok("1") -> run()
    _ -> log("  (skipped: set WATERSHED_INTEGRATION=1 to run live)")
  }
}

@target(javascript)
fn run() -> Nil {
  let _ = {
    use quiet <- promise.await(reconnect_into_a_quiet_room())
    use empty <- promise.await(reconnect_with_nothing_missed())
    use offline <- promise.await(offline_edits_flush_on_go_online())
    use summary <- promise.await(a_policy_summarizes_without_being_asked())
    use history <- promise.await(manual_summary_returns_published_version())
    report([
      #("reconnect_into_a_quiet_room", quiet),
      #("reconnect_with_nothing_missed", empty),
      #("offline_edits_flush_on_go_online", offline),
      #("a_policy_summarizes_without_being_asked", summary),
      #("manual_summary_returns_published_version", history),
    ])
    promise.resolve(Nil)
  }
  Nil
}

// ─────────────────────────────────────────────────────────────────────────────
// Scenarios
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// B writes while A is away, and then the room goes quiet. A has nothing of its
/// own pending, so nothing about its return generates traffic.
///
/// This is the reported defect, reduced — `in_flight=0`, `buffered=0`,
/// `last_seen` frozen below `resubmit`. Nothing arrives after the rejoin, so
/// there is no live operation to notice a gap with, and A must ask for what it
/// missed.
///
/// The window is `go_offline`/`go_online` rather than `force_reconnect` on
/// purpose. `force_reconnect` is away and back inside a second, so a peer's
/// write almost always lands *after* the rejoin — where it is an ordinary
/// out-of-order operation that triggers the reactive catch-up, and the scenario
/// passes whether or not the handshake requests anything. Holding the socket
/// down is what puts the write reliably inside the gap.
fn reconnect_into_a_quiet_room() -> Promise(Bool) {
  use #(document_a, document_b, map_a, map_b) <- promise.await(room("rq"))
  use settled <- promise.await(settle(map_a, map_b))

  watershed.go_offline(document_a)
  use _ <- promise.await(sleep(teardown_milliseconds))

  // The only write in the scenario, and it lands squarely in A's gap.
  watershed.set(map_b, "from-b", json.bool(True))
  use _ <- promise.await(sleep(teardown_milliseconds))

  watershed.go_online(document_a)

  use caught_up <- promise.await(
    wait_until(fn() { watershed.get(map_a, "from-b") == Ok(json.bool(True)) }),
  )

  // Caught up is not the same as live. An edit made now has to reach the wire,
  // which it cannot do from the catching-up holding state.
  watershed.set(map_a, "after", json.string("live"))
  use live <- promise.await(
    wait_until(fn() { watershed.get(map_b, "after") == Ok(json.string("live")) }),
  )

  finish("reconnect_into_a_quiet_room", document_a, document_b, [
    #("settled", settled),
    #("caught_up", caught_up),
    #("live", live),
  ])
}

@target(javascript)
/// The same stall with an empty gap.
///
/// Floodgate sequences the rejoining client's own `join` and reports that SN as
/// the handshake checkpoint, so a reconnect starts out behind even when it
/// missed nothing. A client that reconnected into total silence wedged with an
/// empty gap — nothing to catch up on, and no way to find that out.
///
/// Note A cannot rescue itself: while catching up its edits are withheld from
/// the wire, so they generate no traffic to discover the gap with.
fn reconnect_with_nothing_missed() -> Promise(Bool) {
  use #(document_a, document_b, map_a, map_b) <- promise.await(room("rn"))
  use settled <- promise.await(settle(map_a, map_b))

  watershed.force_reconnect(document_a)
  use _ <- promise.await(sleep(teardown_milliseconds))

  watershed.set(map_a, "after", json.string("live"))
  use live <- promise.await(
    wait_until(fn() { watershed.get(map_b, "after") == Ok(json.string("live")) }),
  )

  finish("reconnect_with_nothing_missed", document_a, document_b, [
    #("settled", settled),
    #("live", live),
  ])
}

@target(javascript)
/// The offline toggle, both legs. `go_offline` holds the socket down rather
/// than cycling it, so this covers a gap of arbitrary length with edits made on
/// both sides of it — the shape `examples/pixel_canvas_lustre` needs.
fn offline_edits_flush_on_go_online() -> Promise(Bool) {
  use #(document_a, document_b, map_a, map_b) <- promise.await(room("of"))
  use settled <- promise.await(settle(map_a, map_b))

  watershed.go_offline(document_a)
  use _ <- promise.await(sleep(teardown_milliseconds))
  let held = watershed.diagnostics(document_a).phase == "reconnecting"

  watershed.set(map_a, "offline-a", json.string("a"))
  watershed.set(map_b, "offline-b", json.string("b"))
  use _ <- promise.await(sleep(teardown_milliseconds))

  // Held means held, in both directions.
  let isolated =
    watershed.get(map_b, "offline-a") == Error(Nil)
    && watershed.get(map_a, "offline-b") == Error(Nil)

  watershed.go_online(document_a)
  use merged <- promise.await(
    wait_until(fn() {
      watershed.get(map_b, "offline-a") == Ok(json.string("a"))
      && watershed.get(map_a, "offline-b") == Ok(json.string("b"))
    }),
  )

  finish("offline_edits_flush_on_go_online", document_a, document_b, [
    #("settled", settled),
    #("held", held),
    #("isolated", isolated),
    #("merged", merged),
  ])
}

@target(javascript)
/// Run the measured long-gap case from `smoke/long_gap_reconnect.mjs`.
/// The observer records real frames without changing their delivery.
pub fn long_gap_reconnect(
  observe_push: fn(String, String) -> Nil,
  stage: fn(String, Int) -> Nil,
  old_session_closed: fn() -> Bool,
  now: fn() -> Int,
  own: fn(fn() -> Nil) -> Nil,
  cancelled: fn() -> Bool,
) -> Promise(Bool) {
  let document_id =
    "watershed-js-long-gap-" <> int.to_string(100_000 + int.random(900_000))
  log("live_js: document " <> document_id)
  use a <- promise.await(long_gap_client(
    document_id,
    "user-a",
    observe_push,
    own,
    cancelled,
  ))
  use <- bool.guard(cancelled(), promise.resolve(False))
  case a {
    Error(reason) -> {
      log("  FAIL long_gap_reconnect: " <> reason)
      promise.resolve(False)
    }
    Ok(a) -> {
      use b <- promise.await(long_gap_client(
        document_id,
        "user-b",
        fn(_, _) { Nil },
        own,
        cancelled,
      ))
      use <- bool.guard(cancelled(), promise.resolve(False))
      case b {
        Error(reason) -> {
          watershed.close(a)
          log("  FAIL long_gap_reconnect: " <> reason)
          promise.resolve(False)
        }
        Ok(b) -> {
          long_gap_case(a, b, stage, old_session_closed, now, cancelled)
        }
      }
    }
  }
}

@target(javascript)
fn long_gap_client(
  document_id: String,
  user: String,
  observe: fn(String, String) -> Nil,
  own: fn(fn() -> Nil) -> Nil,
  cancelled: fn() -> Bool,
) -> Promise(Result(Document(root), String)) {
  use <- bool.guard(
    cancelled(),
    promise.resolve(Error("Long-gap case cancelled")),
  )
  use token <- promise.await(watershed.dev_token(
    secret: secret,
    tenant: tenant,
    document: document_id,
    user_id: user,
  ))
  use <- bool.guard(
    cancelled(),
    promise.resolve(Error("Long-gap case cancelled")),
  )
  let #(ready, resolve) = promise.start()
  let document =
    watershed.connect_observing(
      WatershedConfig(url, tenant, document_id, token, user),
      observe_push: fn(event, payload) {
        observe(event, json.to_string(payload))
      },
      on_ready: resolve,
    )
  own(fn() {
    watershed.close(document)
    resolve(Error("Long-gap case cancelled"))
  })
  case cancelled() {
    True -> resolve(Error("Long-gap case cancelled"))
    False -> Nil
  }
  let _ = {
    use _ <- promise.map(sleep(10_000))
    resolve(Error("Initial connection timed out for " <> user))
  }
  use result <- promise.map(ready)
  case cancelled(), result {
    True, _ -> {
      watershed.close(document)
      Error("Long-gap case cancelled")
    }
    False, Ok(_) -> Ok(document)
    False, Error(reason) -> {
      watershed.close(document)
      Error(reason)
    }
  }
}

@target(javascript)
fn long_gap_case(
  a: Document(root),
  b: Document(root),
  stage: fn(String, Int) -> Nil,
  old_session_closed: fn() -> Bool,
  now: fn() -> Int,
  cancelled: fn() -> Bool,
) -> Promise(Bool) {
  let map_a = watershed.root(a)
  let map_b = watershed.root(b)
  watershed.stop_auto_summarize(a)
  watershed.stop_auto_summarize(b)
  watershed.set(map_a, "base-keep", json.int(1))
  watershed.set(map_a, "base-delete", json.int(1))
  use settled <- promise.await(long_gap_wait(
    100,
    fn() {
      watershed.is_synced(a)
      && watershed.is_synced(b)
      && watershed.entries(map_a) == watershed.entries(map_b)
      && watershed.size(map_a) == 2
    },
    cancelled,
  ))
  use <- long_gap_require(settled, "setup", a, b, cancelled)
  let assert Some(s0) = watershed.diagnostics(a).last_seen_sequence_number
  stage("offline-start", s0)
  watershed.go_offline(a)
  use _ <- promise.await(sleep(teardown_milliseconds))
  use closed <- promise.await(long_gap_wait(100, old_session_closed, cancelled))
  use <- long_gap_require(
    closed && watershed.diagnostics(a).phase == "reconnecting",
    "old session closed",
    a,
    b,
    cancelled,
  )
  watershed.set(map_a, "local-early", json.string("kept"))
  watershed.delete(map_a, "base-delete")
  let assert Some(sb) = watershed.diagnostics(b).last_seen_sequence_number
  use written <- promise.await(long_gap_write(
    b,
    map_b,
    1,
    sb,
    now() + 180_000,
    now,
    cancelled,
  ))
  use <- long_gap_require(
    written,
    "1050 acknowledged messages",
    a,
    b,
    cancelled,
  )
  watershed.set(map_a, "local-late", json.string("kept"))
  let assert Some(remote_end) =
    watershed.diagnostics(b).last_seen_sequence_number
  use <- long_gap_require(
    remote_end - sb == 1050
      && remote_end - s0 > 1000
      && watershed.diagnostics(a).last_seen_sequence_number == Some(s0)
      && watershed.diagnostics(a).in_flight_count > 0
      && watershed.get(map_a, "local-early") == Ok(json.string("kept"))
      && watershed.get(map_a, "local-late") == Ok(json.string("kept"))
      && watershed.get(map_a, "base-delete") == Error(Nil)
      && watershed.get(map_a, "peer-0001") == Error(Nil)
      && watershed.get(map_a, "peer-1050") == Error(Nil)
      && watershed.get(map_b, "local-early") == Error(Nil)
      && watershed.get(map_b, "local-late") == Error(Nil)
      && watershed.get(map_b, "base-delete") == Ok(json.int(1)),
    "measured gap and retained edits",
    a,
    b,
    cancelled,
  )
  stage("resume", remote_end)
  watershed.go_online(a)
  use recovered <- promise.await(long_gap_wait(
    300,
    fn() {
      watershed.diagnostics(a).phase == "ready"
      && watershed.diagnostics(a).resubmit_checkpoint == None
      && watershed.diagnostics(a).in_flight_count == 0
      && watershed.diagnostics(a).buffered_out_of_order_count == 0
      && watershed.is_synced(a)
      && watershed.is_synced(b)
      && watershed.size(map_a) == 1053
      && watershed.entries(map_a) == watershed.entries(map_b)
      && long_gap_values(map_a)
    },
    cancelled,
  ))
  use <- long_gap_require(
    recovered,
    "1053 entries before probe",
    a,
    b,
    cancelled,
  )
  let assert Some(seen) = watershed.diagnostics(a).last_seen_sequence_number
  stage("before-probe", seen)
  watershed.set(map_a, "after-probe", json.string("live"))
  use live <- promise.await(long_gap_wait(
    100,
    fn() {
      watershed.is_synced(a)
      && watershed.is_synced(b)
      && watershed.get(map_b, "after-probe") == Ok(json.string("live"))
      && watershed.size(map_a) == 1054
      && watershed.entries(map_a) == watershed.entries(map_b)
    },
    cancelled,
  ))
  finish("long_gap_reconnect", a, b, [
    #("1054 entries after probe", live && !cancelled()),
  ])
}

@target(javascript)
fn long_gap_write(
  document: Document(root),
  map: SharedMap,
  index: Int,
  previous: Int,
  deadline: Int,
  now: fn() -> Int,
  cancelled: fn() -> Bool,
) -> Promise(Bool) {
  use <- bool.guard(cancelled(), promise.resolve(False))
  case index > 1050, now() >= deadline {
    True, _ -> promise.resolve(True)
    False, True -> promise.resolve(False)
    False, False -> {
      watershed.set(map, long_gap_key(index), json.int(index))
      use synced <- promise.await(long_gap_wait(
        50,
        fn() { now() >= deadline || watershed.is_synced(document) },
        cancelled,
      ))
      case
        synced
        && now() < deadline
        && watershed.is_synced(document)
        && watershed.diagnostics(document).last_seen_sequence_number
        == Some(previous + 1)
      {
        False -> promise.resolve(False)
        True ->
          long_gap_write(
            document,
            map,
            index + 1,
            previous + 1,
            deadline,
            now,
            cancelled,
          )
      }
    }
  }
}

@target(javascript)
fn long_gap_key(index: Int) -> String {
  "peer-" <> string.pad_start(int.to_string(index), to: 4, with: "0")
}

@target(javascript)
fn long_gap_values(map: SharedMap) -> Bool {
  watershed.get(map, "base-keep") == Ok(json.int(1))
  && watershed.get(map, "base-delete") == Error(Nil)
  && watershed.get(map, "local-early") == Ok(json.string("kept"))
  && watershed.get(map, "local-late") == Ok(json.string("kept"))
  && int.range(from: 1, to: 1051, with: True, run: fn(valid, index) {
    valid && watershed.get(map, long_gap_key(index)) == Ok(json.int(index))
  })
}

@target(javascript)
fn long_gap_wait(
  attempts: Int,
  check: fn() -> Bool,
  cancelled: fn() -> Bool,
) -> Promise(Bool) {
  use <- bool.guard(cancelled(), promise.resolve(False))
  case check(), attempts <= 0 {
    True, _ -> promise.resolve(True)
    False, True -> promise.resolve(False)
    False, False -> {
      use _ <- promise.await(sleep(100))
      long_gap_wait(attempts - 1, check, cancelled)
    }
  }
}

@target(javascript)
fn long_gap_require(
  condition: Bool,
  name: String,
  a: Document(root),
  b: Document(root),
  cancelled: fn() -> Bool,
  next: fn() -> Promise(Bool),
) -> Promise(Bool) {
  case condition && !cancelled() {
    True -> next()
    False -> finish("long_gap_reconnect", a, b, [#(name, False)])
  }
}

@target(javascript)
/// The default policy must upload a summary without configuration.
/// A fresh client must load that checkpoint and replay subsequent messages.
fn a_policy_summarizes_without_being_asked() -> Promise(Bool) {
  use #(document_id, document_a, document_b, map_a, map_b) <- promise.await(
    room_named("sm"),
  )
  use settled <- promise.await(settle(map_a, map_b))

  watershed.stop_auto_summarize(document_b)
  use written <- promise.await(write_summary_messages(document_a, map_a, 501))

  use summarized <- promise.await(summarizes_within(document_a, map_a, 50, 500))

  // A post-checkpoint edit, so the joiner applies a delta on top of the blob
  // rather than landing on it exactly.
  watershed.set(map_a, "post", json.string("after-summary"))
  use delivered <- promise.await(
    wait_until(fn() {
      watershed.get(map_b, "post") == Ok(json.string("after-summary"))
    }),
  )

  use document_c <- promise.await(connect_client(document_id, "user-c"))
  let map_c = watershed.root(document_c)
  use joined <- promise.await(
    wait_until(fn() {
      watershed.get(map_c, "post") == Ok(json.string("after-summary"))
    }),
  )
  // It seeded from the checkpoint rather than replaying from zero: its drift
  // counts only what followed the summary it loaded.
  let from_checkpoint =
    watershed.operations_since_summary(document_c) < 500
    && watershed.get(map_c, "tick") == Ok(json.int(1))
    && watershed.get(map_c, "k1") == Ok(json.int(1))

  watershed.close(document_c)
  finish("a_policy_summarizes_without_being_asked", document_a, document_b, [
    #("settled", settled),
    #("written", written),
    #("summarized", summarized),
    #("delivered", delivered),
    #("joined", joined),
    #("from_checkpoint", from_checkpoint),
  ])
}

@target(javascript)
fn manual_summary_returns_published_version() -> Promise(Bool) {
  use #(_document_id, document_a, document_b, map_a, map_b) <- promise.await(
    room_named("vh"),
  )
  watershed.stop_auto_summarize(document_a)
  watershed.stop_auto_summarize(document_b)
  use settled <- promise.await(settle(map_a, map_b))
  watershed.set(map_a, "version", json.int(1))
  use synced <- promise.await(
    wait_until(fn() { watershed.is_synced(document_a) }),
  )
  use published <- promise.await(watershed.summarize(document_a))
  use versions <- promise.await(watershed.get_versions(document_a, count: 1))
  let published_version = case published, versions {
    Ok(version_id), Ok([version]) ->
      version.id == version_id && version.tree_id != version_id
    _, _ -> False
  }
  finish("manual_summary_returns_published_version", document_a, document_b, [
    #("settled", settled),
    #("synced", synced),
    #("published_version", published_version),
  ])
}

@target(javascript)
fn write_summary_messages(
  document: Document(root),
  map: SharedMap,
  remaining: Int,
) -> Promise(Bool) {
  case remaining {
    0 -> promise.resolve(True)
    _ -> {
      watershed.set(map, "tick", json.int(remaining))
      use synced <- promise.await(
        wait_until(fn() { watershed.is_synced(document) }),
      )
      case synced {
        False -> promise.resolve(False)
        True -> write_summary_messages(document, map, remaining - 1)
      }
    }
  }
}

@target(javascript)
/// Write a key, let it sequence, and check whether the drift has fallen under
/// `threshold` — up to `attempts` times. Each write is the sequenced message
/// the policy needs to arm on.
fn summarizes_within(
  document: Document(root),
  map: SharedMap,
  attempts: Int,
  threshold: Int,
) -> Promise(Bool) {
  case watershed.operations_since_summary(document) < threshold, attempts <= 0 {
    True, _ -> promise.resolve(True)
    False, True -> promise.resolve(False)
    False, False -> {
      watershed.set(map, "tick" <> int.to_string(attempts), json.int(attempts))
      use _ <- promise.await(sleep(200))
      summarizes_within(document, map, attempts - 1, threshold)
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Harness
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// Two clients on a document nobody has touched, named per scenario so a failed
/// run leaves a readable trail on the server.
fn room(
  prefix: String,
) -> Promise(#(Document(root), Document(root), SharedMap, SharedMap)) {
  use #(_document, document_a, document_b, map_a, map_b) <- promise.map(
    room_named(prefix),
  )
  #(document_a, document_b, map_a, map_b)
}

@target(javascript)
/// `room`, plus the generated document id — for a scenario that has to connect
/// a third client to the same document later on.
fn room_named(
  prefix: String,
) -> Promise(#(String, Document(root), Document(root), SharedMap, SharedMap)) {
  let document_id =
    "watershed-js-"
    <> prefix
    <> "-"
    <> int.to_string(100_000 + int.random(900_000))
  log("live_js: document " <> document_id)

  use document_a <- promise.await(connect_client(document_id, "user-a"))
  use document_b <- promise.await(connect_client(document_id, "user-b"))
  promise.resolve(#(
    document_id,
    document_a,
    document_b,
    watershed.root(document_a),
    watershed.root(document_b),
  ))
}

@target(javascript)
/// Resolves once the handshake has actually landed, not merely once `connect`
/// has returned a `Document`.
///
/// `connect` is synchronous and hands back a document that is still
/// `Connecting`; the readiness signal is the `on_ready` callback. Editing before
/// that lands is a race the scenarios cannot afford — the setup writes would be
/// the thing under test rather than the reconnect.
fn connect_client(
  document_id: String,
  user: String,
) -> Promise(Document(root)) {
  use token <- promise.await(watershed.dev_token(
    secret: secret,
    tenant: tenant,
    document: document_id,
    user_id: user,
  ))
  let #(ready, resolve) = promise.start()
  let document =
    watershed.connect(
      WatershedConfig(
        url: url,
        tenant: tenant,
        document: document_id,
        token: token,
        user_id: user,
      ),
      on_ready: fn(result) {
        case result {
          Ok(_) -> Nil
          Error(reason) -> log("  " <> user <> " FAILED to connect: " <> reason)
        }
        resolve(Nil)
      },
    )
  use _ <- promise.map(ready)
  document
}

@target(javascript)
/// Establish the session and prove both sides are live before the scenario
/// starts breaking things.
fn settle(map_a: SharedMap, map_b: SharedMap) -> Promise(Bool) {
  watershed.set(map_a, "k1", json.int(1))
  wait_until(fn() { watershed.get(map_b, "k1") == Ok(json.int(1)) })
}

@target(javascript)
/// Poll until `check` passes or the budget runs out. The erlang suite's
/// `wait_until` in the same shape — the JS side had nothing like it, and the
/// example smoke test's chain of hard-coded `delay`s is what it had instead.
fn wait_until(check: fn() -> Bool) -> Promise(Bool) {
  do_wait_until(100, check)
}

@target(javascript)
fn do_wait_until(attempts: Int, check: fn() -> Bool) -> Promise(Bool) {
  case check(), attempts <= 0 {
    True, _ -> promise.resolve(True)
    False, True -> promise.resolve(False)
    False, False -> {
      use _ <- promise.await(sleep(100))
      do_wait_until(attempts - 1, check)
    }
  }
}

@target(javascript)
/// Close the clients, report the scenario, and hand back whether it passed.
/// Diagnostics are printed on failure only — `phase` and `last_seen` against
/// `resubmit` are what distinguish a catch-up stall from an ordinary
/// convergence miss, and the difference is invisible without them.
fn finish(
  name: String,
  document_a: Document(root),
  document_b: Document(root),
  checks: List(#(String, Bool)),
) -> Promise(Bool) {
  let passed = list.all(checks, fn(check) { check.1 })
  case passed {
    True -> log("  PASS " <> name)
    False -> {
      log("  FAIL " <> name <> ": " <> failed_checks(checks))
      log("    A: " <> diagnostics(document_a))
      log("    B: " <> diagnostics(document_b))
    }
  }
  watershed.close(document_a)
  watershed.close(document_b)
  promise.resolve(passed)
}

@target(javascript)
fn failed_checks(checks: List(#(String, Bool))) -> String {
  checks
  |> list.filter(fn(check) { !check.1 })
  |> list.map(fn(check) { check.0 })
  |> string.join(", ")
}

@target(javascript)
fn diagnostics(document: Document(root)) -> String {
  let d = watershed.diagnostics(document)
  d.phase
  <> " last_seen="
  <> opt_int(d.last_seen_sequence_number)
  <> " in_flight="
  <> int.to_string(d.in_flight_count)
  <> " buffered="
  <> int.to_string(d.buffered_out_of_order_count)
  <> " resubmit="
  <> opt_int(d.resubmit_checkpoint)
}

@target(javascript)
fn opt_int(value: Option(Int)) -> String {
  case value {
    Some(n) -> int.to_string(n)
    None -> "-"
  }
}

@target(javascript)
fn report(results: List(#(String, Bool))) -> Nil {
  let failed = list.filter(results, fn(result) { !result.1 })
  case failed {
    [] -> {
      log(
        "LIVE JS PASS: " <> int.to_string(list.length(results)) <> " scenarios",
      )
      exit(0)
    }
    _ -> {
      log("LIVE JS FAIL: " <> failed_checks(results))
      exit(1)
    }
  }
}
