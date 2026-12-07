//// Driver-level presence tests: real `watershed` documents over the
//// in-memory `sluice_js`, exercising both implementations end to end.
////
//// The heartbeat and TTL run on the sluice's *logical* clock via
//// `sluice_js.scheduler`, so ripple-mode expiry is a step (`advance`) rather
//// than a wait.

@target(javascript)
import gleam/dynamic/decode
@target(javascript)
import gleam/json
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{type Option, None, Some}
@target(javascript)
import test_support/expect

@target(javascript)
import watershed
@target(javascript)
import watershed/presence
@target(javascript)
import watershed/presence_js
@target(javascript)
import watershed/runtime
@target(javascript)
import watershed/sluice/frame
@target(javascript)
import watershed/sluice_js
@target(javascript)
import watershed/transport_js

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
type Panel {
  Panel(name: String)
}

@target(javascript)
fn encode_panel(panel: Panel) -> json.Json {
  json.object([#("panel", json.string(panel.name))])
}

@target(javascript)
fn panel_decoder() -> decode.Decoder(Panel) {
  use name <- decode.field("panel", decode.string)
  decode.success(Panel(name))
}

@target(javascript)
fn config() -> presence.Config(Panel) {
  presence.config(encode_panel, panel_decoder())
}

@target(javascript)
/// A recorder for one client: every event, newest last, in a mutable cell.
type Log =
  transport_js.Cell(List(presence.Event(Panel)))

@target(javascript)
fn track(
  sluice: sluice_js.Sluice,
  document: watershed.Document(root),
  config: presence.Config(Panel),
  initial: Panel,
) -> #(presence_js.Handle(Panel), Log) {
  let log = transport_js.new_cell([])
  let handle =
    presence_js.start_with_scheduler(
      document: document,
      config: config,
      initial: initial,
      on_event: fn(event) {
        transport_js.set_cell(log, [event, ..transport_js.get_cell(log)])
      },
      scheduler: sluice_js.scheduler(sluice),
    )
  #(handle, log)
}

@target(javascript)
fn events(log: Log) -> List(presence.Event(Panel)) {
  list.reverse(transport_js.get_cell(log))
}

@target(javascript)
/// The roster as of the most recent event that carried one.
fn roster(log: Log) -> List(presence.PresenceEntry(Panel)) {
  list.fold(events(log), [], fn(latest, event) {
    case event {
      presence.State(entries) | presence.Changed(_, entries) -> entries
      presence.Failed(_) -> latest
    }
  })
}

@target(javascript)
fn failures(log: Log) -> List(presence.PresenceError) {
  list.filter_map(events(log), fn(event) {
    case event {
      presence.Failed(error) -> Ok(error)
      presence.State(_) | presence.Changed(..) -> Error(Nil)
    }
  })
}

@target(javascript)
fn keys_and_panels(
  entries: List(presence.PresenceEntry(Panel)),
) -> List(#(String, String)) {
  list.map(entries, fn(entry) { #(entry.key, entry.meta.name) })
}

@target(javascript)
fn sessions(entries: List(presence.PresenceEntry(Panel))) -> List(String) {
  list.map(entries, fn(entry) { entry.session_id })
}

@target(javascript)
fn unwrap(value: Option(a), default: a) -> a {
  case value {
    Some(inner) -> inner
    None -> default
  }
}

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "presenceSubscriptionCount")
fn subscription_count(runtime: runtime.Runtime) -> Int

// ─────────────────────────────────────────────────────────────────────────────
// Mode negotiation
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
pub fn issue44_start_after_ready_selects_mode_without_reconnect_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-ready")
  let document = sluice_js.connect(sluice, user_id: "alice")
  sluice_js.settle(sluice)
  let #(handle, log) = track(sluice, document, config(), Panel("sudoku"))
  presence_js.mode(handle) |> expect.to_equal(Some(presence.Server))
  sluice_js.settle(sluice)
  let assert [presence.State(_), ..] = events(log)
  presence_js.stop(handle)
  watershed.close(document)
}

@target(javascript)
pub fn issue44_start_after_ready_ripple_has_local_roster_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-ready-ripple")
  sluice_js.disable_presence(sluice)
  let document = sluice_js.connect(sluice, user_id: "alice")
  sluice_js.settle(sluice)
  let #(handle, log) = track(sluice, document, config(), Panel("sudoku"))
  presence_js.mode(handle) |> expect.to_equal(Some(presence.Ripple))
  keys_and_panels(roster(log)) |> expect.to_equal([#("alice", "sudoku")])
  presence_js.stop(handle)
  watershed.close(document)
}

@target(javascript)
pub fn issue44_stop_releases_only_its_own_callbacks_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-stop-tokens")
  let document = sluice_js.connect(sluice, user_id: "alice")
  let owner = watershed.runtime_of(document)
  let #(live, _) = track(sluice, document, config(), Panel("live"))
  let baseline = subscription_count(owner)
  list.each(list.repeat(Nil, 10), fn(_) {
    let #(retired, _) = track(sluice, document, config(), Panel("retired"))
    presence_js.stop(retired)
    presence_js.stop(retired)
  })
  subscription_count(owner) |> expect.to_equal(baseline)
  sluice_js.settle(sluice)
  presence_js.mode(live) |> expect.to_equal(Some(presence.Server))
  presence_js.stop(live)
  subscription_count(owner) |> expect.to_equal(0)
  watershed.close(document)
}

@target(javascript)
pub fn issue44_stop_during_first_ripple_event_does_not_arm_heartbeat_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-reentrant-stop")
  sluice_js.disable_presence(sluice)
  let document = sluice_js.connect(sluice, user_id: "alice")
  let reference = transport_js.new_cell(None)
  let armed = transport_js.new_cell(0)
  let handle =
    presence_js.start_with_scheduler(
      document: document,
      config: config(),
      initial: Panel("local"),
      on_event: fn(_) {
        let assert Some(handle) = transport_js.get_cell(reference)
        presence_js.stop(handle)
      },
      scheduler: transport_js.Scheduler(
        now_milliseconds: fn() { 0 },
        schedule: fn(_, _) {
          transport_js.set_cell(armed, transport_js.get_cell(armed) + 1)
          fn() { Nil }
        },
      ),
    )
  transport_js.set_cell(reference, Some(handle))
  sluice_js.settle(sluice)
  transport_js.get_cell(armed) |> expect.to_equal(0)
  subscription_count(watershed.runtime_of(document)) |> expect.to_equal(0)
  watershed.close(document)
}

@target(javascript)
pub fn issue44_ready_start_failure_releases_both_subscriptions_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-ready-failure")
  sluice_js.disable_presence(sluice)
  let document = sluice_js.connect(sluice, user_id: "alice")
  sluice_js.settle(sluice)
  let #(handle, log) =
    track(
      sluice,
      document,
      presence.with_mode(config(), presence.Server),
      Panel("local"),
    )
  failures(log) |> expect.to_equal([presence.UnsupportedPresence])
  subscription_count(watershed.runtime_of(document)) |> expect.to_equal(0)
  presence_js.stop(handle)
  watershed.close(document)
}

@target(javascript)
pub fn issue44_close_during_ready_replay_releases_startup_resources_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-startup-close")
  sluice_js.disable_presence(sluice)
  let document = sluice_js.connect(sluice, user_id: "alice")
  sluice_js.settle(sluice)
  let armed = transport_js.new_cell(0)
  let handle =
    presence_js.start_with_scheduler(
      document: document,
      config: config(),
      initial: Panel("local"),
      on_event: fn(_) { watershed.close(document) },
      scheduler: transport_js.Scheduler(
        now_milliseconds: fn() { 0 },
        schedule: fn(_, _) {
          transport_js.set_cell(armed, transport_js.get_cell(armed) + 1)
          fn() { Nil }
        },
      ),
    )
  transport_js.get_cell(armed) |> expect.to_equal(0)
  subscription_count(watershed.runtime_of(document)) |> expect.to_equal(0)
  presence_js.stop(handle)
}

@target(javascript)
pub fn issue44_disconnect_between_heartbeat_reports_retires_old_roster_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-two-reports")
  sluice_js.disable_presence(sluice)
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let clock = transport_js.new_cell(0)
  let disconnect_on_report = transport_js.new_cell(False)
  let log = transport_js.new_cell([])
  let a =
    presence_js.start_with_scheduler(
      document: alice,
      config: config(),
      initial: Panel("local"),
      on_event: fn(event) {
        transport_js.set_cell(log, [event, ..transport_js.get_cell(log)])
        case transport_js.get_cell(disconnect_on_report) {
          True -> {
            transport_js.set_cell(disconnect_on_report, False)
            runtime.go_offline(watershed.runtime_of(alice))
          }
          False -> Nil
        }
      },
      scheduler: transport_js.Scheduler(
        now_milliseconds: fn() { transport_js.get_cell(clock) },
        schedule: fn(_, _) { fn() { Nil } },
      ),
    )
  let #(b, _) = track(sluice, bob, config(), Panel("remote"))
  sluice_js.settle(sluice)
  keys_and_panels(roster(log))
  |> expect.to_equal([#("alice", "local"), #("bob", "remote")])
  runtime.go_offline(watershed.runtime_of(alice))
  transport_js.set_cell(clock, 100_000)
  transport_js.set_cell(log, [])
  transport_js.set_cell(disconnect_on_report, True)
  runtime.go_online(watershed.runtime_of(alice))
  sluice_js.settle(sluice)
  events(log) |> list.length |> expect.to_equal(1)
  presence_js.local_session(a) |> expect.to_equal(None)
  presence_js.stop(a)
  presence_js.stop(b)
  watershed.close(alice)
  watershed.close(bob)
}

@target(javascript)
pub fn issue44_ripple_facade_unsubscribe_does_not_cancel_another_document_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "presence-facade-token")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let alice_events = transport_js.new_cell(0)
  let bob_events = transport_js.new_cell(0)
  let retired =
    watershed.subscribe_ripples(alice, fn(_) {
      transport_js.set_cell(
        alice_events,
        transport_js.get_cell(alice_events) + 1,
      )
    })
  let live =
    watershed.subscribe_ripples(bob, fn(_) {
      transport_js.set_cell(bob_events, transport_js.get_cell(bob_events) + 1)
    })
  sluice_js.settle(sluice)
  watershed.unsubscribe(retired)
  watershed.unsubscribe(retired)
  watershed.submit_ripple(alice, ripple_type: "test", content: json.null())
  watershed.submit_ripple(bob, ripple_type: "test", content: json.null())
  sluice_js.settle(sluice)
  transport_js.get_cell(alice_events) |> expect.to_equal(0)
  transport_js.get_cell(bob_events) |> expect.to_equal(1)
  watershed.unsubscribe(live)
  watershed.close(alice)
  watershed.close(bob)
}

@target(javascript)
pub fn issue44_ready_start_installs_ripple_callback_before_synchronous_inbound_data_test() -> Nil {
  let reference = transport_js.new_cell(None)
  let broadcasts = transport_js.new_cell(0)
  let document =
    watershed.connect_via(
      tenant: "default",
      document: "presence-inline",
      user_id: "alice",
      transport: runtime.Transport(connect: fn(callbacks) {
        transport_js.set_cell(reference, Some(callbacks))
        runtime.TransportHandle(
          push: fn(event, _) {
            case event {
              "submitSignal" -> {
                transport_js.set_cell(
                  broadcasts,
                  transport_js.get_cell(broadcasts) + 1,
                )
                callbacks.on_event(
                  "signal",
                  frame.encode_signal(
                    "peer-session",
                    presence.encode_ripple("bob", encode_panel, Panel("remote")),
                  )
                    |> json.to_string,
                )
              }
              _ -> Nil
            }
          },
          close: fn() { Nil },
          drop: fn() { Nil },
          hold: fn() { Nil },
          resume: fn() { Nil },
        )
      }),
      on_ready: fn(_) { Nil },
    )
  let assert Some(callbacks) = transport_js.get_cell(reference)
  callbacks.on_event(
    "connect_document_success",
    frame.encode_connected(
      client_id: "local-session",
      tenant_id: "default",
      document_id: "presence-inline",
      scopes: ["doc:read", "doc:write"],
      checkpoint_sequence_number: 0,
      initial_clients: ["local-session"],
      initial_messages: [],
      timestamp: 0,
      presence_v1: False,
    )
      |> json.to_string,
  )
  let log = transport_js.new_cell([])
  let timer = transport_js.new_cell(None)
  let cancelled = transport_js.new_cell(0)
  let handle =
    presence_js.start_with_scheduler(
      document: document,
      config: config(),
      initial: Panel("local"),
      on_event: fn(event) {
        transport_js.set_cell(log, [event, ..transport_js.get_cell(log)])
      },
      scheduler: transport_js.Scheduler(
        now_milliseconds: fn() { 0 },
        schedule: fn(action, _) {
          transport_js.set_cell(timer, Some(action))
          fn() {
            transport_js.set_cell(
              cancelled,
              transport_js.get_cell(cancelled) + 1,
            )
          }
        },
      ),
    )
  keys_and_panels(roster(log))
  |> expect.to_equal([#("alice", "local"), #("bob", "remote")])
  presence_js.stop(handle)
  subscription_count(watershed.runtime_of(document)) |> expect.to_equal(0)
  transport_js.get_cell(cancelled) |> expect.to_equal(1)
  let assert Some(stale_tick) = transport_js.get_cell(timer)
  stale_tick()
  transport_js.get_cell(broadcasts) |> expect.to_equal(1)
  watershed.close(document)
}

@target(javascript)
pub fn auto_selects_server_mode_when_advertised_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-auto")
  let document = sluice_js.connect(sluice, user_id: "alice")
  let #(handle, _log) = track(sluice, document, config(), Panel("sudoku"))
  sluice_js.settle(sluice)

  presence_js.mode(handle) |> expect.to_equal(Some(presence.Server))
}

@target(javascript)
pub fn auto_falls_back_to_ripple_without_the_capability_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-fallback")
  sluice_js.disable_presence(sluice)
  let document = sluice_js.connect(sluice, user_id: "alice")
  let #(handle, _log) = track(sluice, document, config(), Panel("sudoku"))
  sluice_js.settle(sluice)

  presence_js.mode(handle) |> expect.to_equal(Some(presence.Ripple))
}

@target(javascript)
/// Forcing `Server` against a server without the lane is an error, not a quiet
/// downgrade — the caller asked for connection-backed presence and would
/// otherwise silently get heartbeat presence instead.
pub fn forced_server_mode_without_the_capability_fails_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-forced")
  sluice_js.disable_presence(sluice)
  let document = sluice_js.connect(sluice, user_id: "alice")
  let #(_handle, log) =
    track(
      sluice,
      document,
      presence.with_mode(config(), presence.Server),
      Panel("sudoku"),
    )
  sluice_js.settle(sluice)

  failures(log) |> expect.to_equal([presence.UnsupportedPresence])
}

// ─────────────────────────────────────────────────────────────────────────────
// Server mode
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// The headline property: a late client learns the whole roster at once. Under
/// the old heartbeat model it would have waited out each peer's next beat.
pub fn a_late_client_receives_every_existing_session_at_once_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-late")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, _log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)

  // Carol arrives with the room already populated, and takes no heartbeat to
  // find out about it.
  let carol = sluice_js.connect(sluice, user_id: "carol")
  let #(_c, log_c) = track(sluice, carol, config(), Panel("board"))
  sluice_js.settle(sluice)

  let assert [presence.State(entries), ..] = events(log_c)
  keys_and_panels(entries)
  |> expect.to_equal([#("alice", "sudoku"), #("bob", "text")])
}

@target(javascript)
pub fn two_tabs_of_one_user_are_two_server_sessions_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-tabs")
  let tab_one = sluice_js.connect(sluice, user_id: "alice")
  let tab_two = sluice_js.connect(sluice, user_id: "alice")
  let #(_one, _log_one) = track(sluice, tab_one, config(), Panel("sudoku"))
  let #(_two, _log_two) = track(sluice, tab_two, config(), Panel("text"))
  sluice_js.settle(sluice)

  let watcher = sluice_js.connect(sluice, user_id: "bob")
  let #(_w, log_w) = track(sluice, watcher, config(), Panel("board"))
  sluice_js.settle(sluice)

  let assert [presence.State(entries), ..] = events(log_w)
  keys_and_panels(entries)
  |> expect.to_equal([#("alice", "sudoku"), #("alice", "text")])
  presence.by_key(entries, "alice") |> list.length |> expect.to_equal(2)
}

@target(javascript)
pub fn a_metadata_update_replaces_that_session_only_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-update")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(handle_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)

  presence_js.update(handle_a, Panel("board"))
  sluice_js.settle(sluice)

  keys_and_panels(roster(log_b))
  |> expect.to_equal([#("alice", "board"), #("bob", "text")])
}

@target(javascript)
/// Socket loss removes presence with no browser involvement and no TTL — the
/// property that motivates server presence in the first place.
pub fn a_disconnect_removes_that_session_for_peers_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-drop")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)

  sluice_js.disconnect(sluice, alice)
  sluice_js.settle(sluice)

  keys_and_panels(roster(log_b)) |> expect.to_equal([#("bob", "text")])
}

@target(javascript)
pub fn transport_close_removes_presence_without_an_explicit_sluice_disconnect_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-close")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(_a, _) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)
  watershed.close(alice)
  sluice_js.settle(sluice)
  keys_and_panels(roster(log_b)) |> expect.to_equal([#("bob", "text")])
  watershed.close(bob)
}

@target(javascript)
pub fn nonpositive_effective_ripple_timing_is_rejected_but_server_timing_is_unused_test() -> Nil {
  list.each([#(0, 100), #(-1, 100), #(100, 0), #(100, -1)], fn(timing) {
    list.each([presence.Ripple, presence.Auto, presence.Server], fn(mode) {
      let sluice =
        sluice_js.start(tenant: "default", document: "presence-invalid")
      case mode {
        presence.Server -> Nil
        _ -> sluice_js.disable_presence(sluice)
      }
      let document = sluice_js.connect(sluice, user_id: "alice")
      let cfg =
        config()
        |> presence.with_mode(mode)
        |> presence.with_ripple_timing(timing.0, timing.1)
      let #(_handle, log) = track(sluice, document, cfg, Panel("test"))
      // Select the mode without advancing the logical timer queue.
      sluice_js.settle(sluice)
      case mode {
        presence.Server -> failures(log) |> expect.to_equal([])
        _ -> {
          failures(log)
          |> expect.to_equal([
            presence.Rejected(
              "invalid_ripple_timing",
              "ripple heartbeat and TTL must be positive",
            ),
          ])
          subscription_count(watershed.runtime_of(document))
          |> expect.to_equal(0)
        }
      }
      watershed.close(document)
    })
  })
}

@target(javascript)
/// A reconnect mints a new session, and the rejoin carries whatever metadata is
/// current — including a change made while the socket was down.
pub fn a_reconnect_rejoins_with_the_latest_metadata_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-rejoin")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(handle_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)

  let before = unwrap(presence_js.local_session(handle_a), "")

  sluice_js.drop(sluice, alice)
  sluice_js.settle(sluice)
  // Metadata moves while there is no session to push it to.
  presence_js.update(handle_a, Panel("board"))
  sluice_js.rejoin(sluice, alice)
  sluice_js.settle(sluice)

  let after = unwrap(presence_js.local_session(handle_a), "")
  after |> expect.to_not_equal(before)

  keys_and_panels(roster(log_b))
  |> expect.to_equal([#("alice", "board"), #("bob", "text")])
  sessions(roster(log_b)) |> list.contains(before) |> expect.to_be_false
}

@target(javascript)
/// An update arriving after the socket is gone must not recreate a presence the
/// server has already cleaned up.
pub fn an_update_racing_a_disconnect_resurrects_nothing_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-race")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(handle_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)

  sluice_js.disconnect(sluice, alice)
  presence_js.update(handle_a, Panel("board"))
  sluice_js.settle(sluice)

  keys_and_panels(roster(log_b)) |> expect.to_equal([#("bob", "text")])
}

@target(javascript)
pub fn stopping_leaves_immediately_in_server_mode_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "presence-stop")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(handle_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))
  sluice_js.settle(sluice)

  presence_js.stop(handle_a)
  sluice_js.settle(sluice)

  keys_and_panels(roster(log_b)) |> expect.to_equal([#("bob", "text")])
}

// ─────────────────────────────────────────────────────────────────────────────
// Ripple mode
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
fn ripple_config() -> presence.Config(Panel) {
  presence.config(encode_panel, panel_decoder())
  |> presence.with_mode(presence.Ripple)
  |> presence.with_ripple_timing(
    heartbeat_milliseconds: 2000,
    ttl_milliseconds: 6500,
  )
}

@target(javascript)
pub fn ripple_mode_announces_and_receives_peers_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "ripple-basic")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(_a, _log_a) = track(sluice, alice, ripple_config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, ripple_config(), Panel("text"))
  sluice_js.settle(sluice)

  keys_and_panels(roster(log_b))
  |> expect.to_equal([#("alice", "sudoku"), #("bob", "text")])
}

@target(javascript)
/// The bug the old roster had: two tabs of one user used to overwrite each
/// other, because the roster was keyed by user rather than by session.
pub fn two_tabs_of_one_user_are_two_ripple_sessions_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "ripple-tabs")
  let tab_one = sluice_js.connect(sluice, user_id: "alice")
  let tab_two = sluice_js.connect(sluice, user_id: "alice")
  let watcher = sluice_js.connect(sluice, user_id: "bob")
  let #(_one, _log_one) =
    track(sluice, tab_one, ripple_config(), Panel("sudoku"))
  let #(_two, _log_two) = track(sluice, tab_two, ripple_config(), Panel("text"))
  let #(_w, log_w) = track(sluice, watcher, ripple_config(), Panel("board"))
  sluice_js.settle(sluice)

  let entries = presence.by_key(roster(log_w), "alice")
  list.length(entries) |> expect.to_equal(2)
  keys_and_panels(entries)
  |> expect.to_equal([#("alice", "sudoku"), #("alice", "text")])
}

@target(javascript)
/// Two sessions under one key expire independently: silence one tab and the
/// other survives. Driven by the logical clock, so nothing waits.
pub fn ripple_sessions_expire_independently_test() -> Nil {
  let sluice = sluice_js.start(tenant: "default", document: "ripple-ttl")
  let tab_one = sluice_js.connect(sluice, user_id: "alice")
  let tab_two = sluice_js.connect(sluice, user_id: "alice")
  let watcher = sluice_js.connect(sluice, user_id: "bob")
  let #(one, _log_one) =
    track(sluice, tab_one, ripple_config(), Panel("sudoku"))
  let #(_two, _log_two) = track(sluice, tab_two, ripple_config(), Panel("text"))
  let #(_w, log_w) = track(sluice, watcher, ripple_config(), Panel("board"))
  sluice_js.settle(sluice)

  // One tab goes quiet; the others keep beating past the TTL.
  presence_js.stop(one)
  advance_beats(sluice, 5)

  let alice_sessions = presence.by_key(roster(log_w), "alice")
  keys_and_panels(alice_sessions) |> expect.to_equal([#("alice", "text")])
}

@target(javascript)
/// Step the logical clock one heartbeat at a time, settling the sluice between
/// each so the ripples a beat emits are delivered before the next one fires.
fn advance_beats(sluice: sluice_js.Sluice, beats: Int) -> Nil {
  case beats {
    0 -> Nil
    _ -> {
      sluice_js.advance(sluice, 2000)
      sluice_js.settle(sluice)
      advance_beats(sluice, beats - 1)
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Independence from raw ripples
// ─────────────────────────────────────────────────────────────────────────────

@target(javascript)
/// Presence and raw ripple traffic share a transport but not a lane: an app's
/// own ripples must not reach presence, and presence must not surface on the
/// app's ripple subscriber as something it has to filter.
pub fn raw_ripples_stay_independent_of_presence_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "ripple-independent")
  let alice = sluice_js.connect(sluice, user_id: "alice")
  let bob = sluice_js.connect(sluice, user_id: "bob")
  let #(_a, _log_a) = track(sluice, alice, config(), Panel("sudoku"))
  let #(_b, log_b) = track(sluice, bob, config(), Panel("text"))

  let seen = transport_js.new_cell(0)
  watershed.subscribe_ripples(bob, fn(_ripple) {
    transport_js.set_cell(seen, transport_js.get_cell(seen) + 1)
  })
  sluice_js.settle(sluice)

  // Presence is genuinely running, so "no new events" below means the ripple
  // was ignored rather than that nothing was ever listening.
  let before = list.length(events(log_b))
  before |> expect.to_not_equal(0)

  watershed.submit_ripple(
    alice,
    ripple_type: "confetti",
    content: json.object([#("kind", json.string("confetti"))]),
  )
  sluice_js.settle(sluice)

  // The app's ripple arrived...
  transport_js.get_cell(seen) |> expect.to_equal(1)
  // ...and presence did not react to it.
  list.length(events(log_b)) |> expect.to_equal(before)
}
