//// A measured reconnect against Floodgate with retained native map edits.
//// Run only with separate server and runtime admission.

@internal
pub const compilation_target = "erlang"

@target(erlang)
import aquamarine
@target(erlang)
import aquamarine/channel.{type Channel}
@target(erlang)
import aquamarine/phoenix
@target(erlang)
import envoy
@target(erlang)
import gleam/dict
@target(erlang)
import gleam/dynamic/decode
@target(erlang)
import gleam/erlang/process.{type Pid, type Subject}
@target(erlang)
import gleam/int
@target(erlang)
import gleam/io
@target(erlang)
import gleam/json.{type Json}
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{type Option, None, Some}
@target(erlang)
import gleam/otp/actor
@target(erlang)
import gleam/result
@target(erlang)
import gleam/string
@target(erlang)
import signet/types as token
@target(erlang)
import spillway/message.{ConnectMessage}
@target(erlang)
import spillway/types.{Client, ClientCapabilities, ClientDetails, WriteMode}
@target(erlang)
import test_support/expect
@target(erlang)
import watershed/map_kernel
@target(erlang)
import watershed/runtime_beam as runtime
@target(erlang)
import watershed/wire
@target(erlang)
import watershed/wire/fluid_container as container
@target(erlang)
import watershed/wire/op
@target(erlang)
import watershed/wire/socket
@target(erlang)
import watershed_beam

@target(erlang)
type Millisecond {
  Millisecond
}

@target(erlang)
@external(erlang, "erlang", "monotonic_time")
fn now(unit: Millisecond) -> Int

@target(erlang)
type Span {
  Span(count: Int, first: Int, last: Int)
}

@target(erlang)
type Evidence {
  Evidence(
    clients: List(String),
    checkpoint: Int,
    initial: Span,
    requests: List(Int),
    responses: List(Span),
    leaves: List(String),
    submitted: List(String),
    acknowledged: List(String),
    errors: List(String),
  )
}

@target(erlang)
type Attempt {
  Attempt(
    id: Int,
    owner: Pid,
    monitor: process.Monitor,
    callbacks: runtime.TransportCallbacks,
    channel: Option(Channel),
    closing: Bool,
    notified: Bool,
  )
}

@target(erlang)
type Gate {
  Gate(
    self: Subject(GateMessage),
    caller: process.Monitor,
    topic: String,
    token: String,
    next: Int,
    hold_epoch: Int,
    held: Bool,
    pending: Option(runtime.TransportCallbacks),
    active: Option(Attempt),
    evidence: Evidence,
  )
}

@target(erlang)
type GateMessage {
  Connect(runtime.TransportCallbacks)
  Hold(Subject(Result(Nil, String)))
  Release(Subject(Result(Nil, String)))
  Stop(Subject(Result(Nil, String)))
  Inspect(Subject(#(Evidence, Bool)))
  Opened(Int, Channel)
  Incoming(Int, String, Json)
  Sent(Int, String, Json)
  Ended(Int, String)
  Close(Int)
  AttemptExpired(Int)
  CloseExpired(Int)
  HoldExpired(Int)
  Down(process.Down)
}

@target(erlang)
type CaseMessage {
  OwnGate(Subject(GateMessage))
  OwnRuntime(Subject(runtime.Msg))
  Completed(Result(Nil, String))
  CaseDown(process.Down)
}

@target(erlang)
pub fn long_gap_reconnect_preserves_pending_edits_test() -> Nil {
  case envoy.get("WATERSHED_INTEGRATION") {
    Ok("1") -> {
      let replies = process.new_subject()
      let worker =
        process.spawn_unlinked(fn() {
          process.send(replies, Completed(run_case(replies)))
          process.sleep(5000)
        })
      let monitor = process.monitor(worker)
      let selector =
        process.new_selector()
        |> process.select(replies)
        |> process.select_monitors(CaseDown)
      let outcome = supervise(selector, now(Millisecond) + 240_000, [], [])
      let stopped = stop_owner(worker)
      process.demonitor_process(monitor)
      case outcome {
        Error(reason) -> io.println("LONG_GAP_BEAM_FAIL " <> reason)
        Ok(Nil) -> io.println("LONG_GAP_BEAM_PASS")
      }
      outcome |> expect.to_equal(Ok(Nil))
      stopped |> expect.to_be_true()
    }
    _ ->
      io.println("Skipped: set WATERSHED_INTEGRATION=1 for long-gap reconnect")
  }
}

@target(erlang)
fn supervise(
  selector: process.Selector(CaseMessage),
  deadline: Int,
  gates: List(Subject(GateMessage)),
  runtimes: List(Subject(runtime.Msg)),
) -> Result(Nil, String) {
  case
    process.selector_receive(selector, int.max(0, deadline - now(Millisecond)))
  {
    Ok(OwnGate(gate)) ->
      supervise(selector, deadline, [gate, ..gates], runtimes)
    Ok(OwnRuntime(runtime)) ->
      supervise(selector, deadline, gates, [runtime, ..runtimes])
    outcome -> {
      let cleanup = cleanup(gates, runtimes)
      use _ <- result.try(cleanup)
      case outcome {
        Ok(Completed(result)) -> result
        Ok(CaseDown(_)) -> Error("The case worker exited before reporting")
        Error(_) -> Error("The 240-second case watchdog expired")
        _ -> Error("Unexpected supervisor message")
      }
    }
  }
}

@target(erlang)
fn cleanup(
  gates: List(Subject(GateMessage)),
  runtimes: List(Subject(runtime.Msg)),
) -> Result(Nil, String) {
  let closed =
    list.map(gates, fn(gate) {
      let reply = process.new_subject()
      process.send(gate, Stop(reply))
      case process.receive(reply, 3000) {
        Ok(outcome) -> outcome
        Error(_) ->
          case process.subject_owner(gate) {
            Ok(owner) ->
              case process.is_alive(owner) {
                True -> Error("Gate cleanup timed out")
                False -> Ok(Nil)
              }
            _ -> Ok(Nil)
          }
      }
    })
  let stopped =
    list.map(runtimes, fn(runtime) {
      process.send(runtime, runtime.Shutdown)
      case process.subject_owner(runtime) {
        Ok(owner) -> stop_owner(owner)
        Error(_) -> True
      }
    })
  use _ <- result.try(list.try_map(closed, fn(outcome) { outcome }))
  check(
    list.all(stopped, fn(value) { value }),
    "Runtime cleanup did not finish",
  )
}

@target(erlang)
fn stop_owner(owner: Pid) -> Bool {
  case process.is_alive(owner) {
    False -> True
    True -> {
      process.kill(owner)
      wait(1000, fn() { !process.is_alive(owner) })
    }
  }
}

@target(erlang)
fn run_case(owned: Subject(CaseMessage)) -> Result(Nil, String) {
  let document =
    "watershed-beam-long-gap-" <> int.to_string(int.random(1_000_000))
  io.println("long_gap document=" <> document)
  let token_a =
    watershed_beam.dev_token(
      secret: "levee-dev-secret-change-in-production",
      tenant: "dev-tenant",
      document: document,
      user_id: "user-a",
    )
  let token_b =
    watershed_beam.dev_token(
      secret: "levee-dev-secret-change-in-production",
      tenant: "dev-tenant",
      document: document,
      user_id: "user-b",
    )
  let topic = "document:dev-tenant:" <> document
  use gate_a <- result.try(start_gate(topic, token_a))
  process.send(owned, OwnGate(gate_a))
  use gate_b <- result.try(start_gate(topic, token_b))
  process.send(owned, OwnGate(gate_b))
  use a <- result.try(start_client(document, "user-a", token_a, gate_a, owned))
  use b <- result.try(start_client(document, "user-b", token_b, gate_b, owned))
  let outcome = scenario(a, b, gate_a, gate_b)
  let #(evidence, _) = inspect(gate_a)
  io.println("long_gap evidence=" <> string.inspect(evidence))
  outcome
}

@target(erlang)
fn start_client(
  document: String,
  user: String,
  jwt: String,
  gate: Subject(GateMessage),
  owned: Subject(CaseMessage),
) -> Result(Subject(runtime.Msg), String) {
  let message =
    ConnectMessage(
      tenant_id: "dev-tenant",
      document_id: document,
      token: Some(jwt),
      client: Client(
        mode: WriteMode,
        details: ClientDetails(
          capabilities: ClientCapabilities(True),
          client_type: Some("watershed"),
          environment: None,
          device: None,
        ),
        permission: [],
        user: token.User(user, dict.new()),
        scopes: ["doc:read", "doc:write", "summary:write"],
        timestamp: None,
      ),
      versions: ["^0.1.0"],
      driver_version: None,
      mode: WriteMode,
      nonce: None,
      epoch: None,
      supported_features: None,
      relay_user_agent: None,
    )
  use client <- result.try(
    runtime.start_with_transport(
      host: "127.0.0.1",
      port: 4000,
      connect_message: message,
      transport: runtime.Transport(fn(callbacks) {
        process.send(gate, Connect(callbacks))
      }),
    )
    |> result.map_error(string.inspect),
  )
  process.send(owned, OwnRuntime(client))
  use _ <- result.try(runtime.await_ready(client))
  process.send(client, runtime.SetAutoSummary(None))
  Ok(client)
}

@target(erlang)
fn scenario(
  a: Subject(runtime.Msg),
  b: Subject(runtime.Msg),
  gate_a: Subject(GateMessage),
  gate_b: Subject(GateMessage),
) -> Result(Nil, String) {
  use _ <- result.try(runtime.set_checked(
    a,
    "watershed/root",
    "base-keep",
    json.int(1),
  ))
  use _ <- result.try(runtime.set_checked(
    a,
    "watershed/root",
    "base-delete",
    json.int(1),
  ))
  use _ <- result.try(check(
    wait(10_000, fn() {
      runtime.is_synced(a)
      && runtime.is_synced(b)
      && entries(a) == entries(b)
      && list.length(entries(a)) == 2
    }),
    "Setup did not synchronize",
  ))
  let assert Some(s0) = runtime.connection_observation(a).sequence_number
  let assert Some(old_client) = runtime.connection_observation(a).client_id
  use _ <- result.try(control(gate_a, Hold))
  process.send(a, runtime.DropChannel)
  use _ <- result.try(check(
    wait(10_000, fn() {
      let #(a_trace, active) = inspect(gate_a)
      let #(b_trace, _) = inspect(gate_b)
      !active
      && a_trace.errors == []
      && list.contains(b_trace.leaves, old_client)
      && runtime.connection_observation(a).phase == "reconnecting"
    }),
    "Old receiver did not stop before the measured interval",
  ))
  use _ <- result.try(runtime.set_checked(
    a,
    "watershed/root",
    "local-early",
    json.string("kept"),
  ))
  use _ <- result.try(runtime.delete_checked(a, "watershed/root", "base-delete"))
  let assert Some(sb) = runtime.connection_observation(b).sequence_number
  use _ <- result.try(write_peer(b, 1, sb, now(Millisecond) + 180_000))
  use _ <- result.try(runtime.set_checked(
    a,
    "watershed/root",
    "local-late",
    json.string("kept"),
  ))
  let assert Some(remote_end) =
    runtime.connection_observation(b).sequence_number
  use _ <- result.try(check(
    remote_end - sb == 1050
      && remote_end - s0 > 1000
      && runtime.connection_observation(a).sequence_number == Some(s0)
      && runtime.connection_observation(a).in_flight_count > 0
      && value(a, "local-early") == Some(json.string("kept"))
      && value(a, "local-late") == Some(json.string("kept"))
      && value(a, "base-delete") == None
      && value(a, "peer-0001") == None
      && value(a, "peer-1050") == None
      && value(b, "local-early") == None
      && value(b, "local-late") == None
      && value(b, "base-delete") == Some(json.int(1)),
    "The gap or retained-edit precondition failed",
  ))
  use _ <- result.try(control(gate_a, Release))
  use _ <- result.try(check(
    wait(30_000, fn() {
      let observation = runtime.connection_observation(a)
      observation.phase == "ready"
      && observation.in_flight_count == 0
      && runtime.is_synced(a)
      && runtime.is_synced(b)
      && list.length(entries(a)) == 1053
      && entries(a) == entries(b)
      && expected_values(a)
    }),
    "Recovery did not produce 1053 entries before the probe",
  ))
  let #(evidence, _) = inspect(gate_a)
  let wanted = ["delete:base-delete", "set:local-early", "set:local-late"]
  use _ <- result.try(check(
    evidence.errors == []
      && list.length(list.unique(evidence.clients)) == 2
      && evidence.checkpoint - s0 > 1000
      && evidence.initial.count == 1000
      && evidence.initial.first > s0 + 1
      && evidence.initial.last == evidence.checkpoint
      && reached(a, evidence.checkpoint)
      && list.contains(evidence.requests, s0)
      && list.any(evidence.responses, fn(span) {
      span.count > 1000
      && span.first == s0 + 1
      && span.last >= evidence.checkpoint
    })
      && list.sort(evidence.submitted, string.compare) == wanted
      && list.sort(evidence.acknowledged, string.compare) == wanted,
    "Real recovery-frame or exactly-once mutation evidence failed",
  ))
  use _ <- result.try(runtime.set_checked(
    a,
    "watershed/root",
    "after-probe",
    json.string("live"),
  ))
  check(
    wait(10_000, fn() {
      runtime.is_synced(a)
      && runtime.is_synced(b)
      && value(b, "after-probe") == Some(json.string("live"))
      && list.length(entries(a)) == 1054
      && entries(a) == entries(b)
    }),
    "The post-recovery probe did not produce 1054 entries",
  )
}

@target(erlang)
fn write_peer(
  b: Subject(runtime.Msg),
  index: Int,
  previous: Int,
  deadline: Int,
) -> Result(Nil, String) {
  case index > 1050 {
    True -> Ok(Nil)
    False -> {
      use _ <- result.try(check(
        now(Millisecond) < deadline,
        "Peer generation exceeded 180 seconds",
      ))
      use _ <- result.try(runtime.set_checked(
        b,
        "watershed/root",
        key(index),
        json.int(index),
      ))
      use _ <- result.try(check(
        wait(int.min(5000, deadline - now(Millisecond)), fn() {
          runtime.is_synced(b)
        }),
        "Peer acknowledgement timed out",
      ))
      use _ <- result.try(check(
        now(Millisecond) < deadline
          && runtime.connection_observation(b).sequence_number
          == Some(previous + 1),
        "A peer write did not advance exactly one sequenced message",
      ))
      write_peer(b, index + 1, previous + 1, deadline)
    }
  }
}

@target(erlang)
fn entries(client: Subject(runtime.Msg)) -> List(#(String, Json)) {
  process.call(client, 1000, fn(reply) {
    runtime.GetEntries("watershed/root", reply)
  })
}

@target(erlang)
fn reached(client: Subject(runtime.Msg), checkpoint: Int) -> Bool {
  case runtime.connection_observation(client).sequence_number {
    Some(sequence) -> sequence >= checkpoint
    None -> False
  }
}

@target(erlang)
fn value(client: Subject(runtime.Msg), key: String) -> Option(Json) {
  entries(client) |> list.key_find(key) |> option.from_result
}

@target(erlang)
fn key(index: Int) -> String {
  "peer-" <> string.pad_start(int.to_string(index), to: 4, with: "0")
}

@target(erlang)
fn expected_values(client: Subject(runtime.Msg)) -> Bool {
  let values = entries(client)
  list.key_find(values, "base-keep") == Ok(json.int(1))
  && list.key_find(values, "base-delete") == Error(Nil)
  && list.key_find(values, "local-early") == Ok(json.string("kept"))
  && list.key_find(values, "local-late") == Ok(json.string("kept"))
  && int.range(from: 1, to: 1051, with: True, run: fn(valid, index) {
    valid && list.key_find(values, key(index)) == Ok(json.int(index))
  })
}

@target(erlang)
fn wait(milliseconds: Int, predicate: fn() -> Bool) -> Bool {
  wait_until(now(Millisecond) + int.max(0, milliseconds), predicate)
}

@target(erlang)
fn wait_until(deadline: Int, predicate: fn() -> Bool) -> Bool {
  case predicate(), now(Millisecond) >= deadline {
    True, _ -> True
    False, True -> False
    False, False -> {
      process.sleep(10)
      wait_until(deadline, predicate)
    }
  }
}

@target(erlang)
fn check(condition: Bool, reason: String) -> Result(Nil, String) {
  case condition {
    True -> Ok(Nil)
    False -> Error(reason)
  }
}

@target(erlang)
fn start_gate(
  topic: String,
  token: String,
) -> Result(Subject(GateMessage), String) {
  let caller = process.self()
  actor.new_with_initialiser(1000, fn(self) {
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(Down)
    Ok(
      actor.initialised(Gate(
        self: self,
        caller: process.monitor(caller),
        topic: topic,
        token: token,
        next: 0,
        hold_epoch: 0,
        held: False,
        pending: None,
        active: None,
        evidence: Evidence([], 0, Span(0, 0, 0), [], [], [], [], [], []),
      ))
      |> actor.selecting(selector)
      |> actor.returning(self),
    )
  })
  |> actor.on_message(handle_gate)
  |> actor.start
  |> result.map(fn(started) {
    let assert Ok(owner) = process.subject_owner(started.data)
    process.unlink(owner)
    started.data
  })
  |> result.map_error(string.inspect)
}

@target(erlang)
fn control(
  gate: Subject(GateMessage),
  command: fn(Subject(Result(Nil, String))) -> GateMessage,
) -> Result(Nil, String) {
  let reply = process.new_subject()
  process.send(gate, command(reply))
  process.receive(reply, 1000)
  |> result.replace_error("Gate control timed out")
  |> result.flatten
}

@target(erlang)
fn inspect(gate: Subject(GateMessage)) -> #(Evidence, Bool) {
  process.call(gate, 1000, Inspect)
}

@target(erlang)
fn handle_gate(
  state: Gate,
  message: GateMessage,
) -> actor.Next(Gate, GateMessage) {
  case message {
    Connect(callbacks) -> {
      // Retain one latest attempt. Do not open a socket while held or closing.
      actor.continue(open_pending(Gate(..state, pending: Some(callbacks))))
    }
    Hold(reply) -> {
      let epoch = state.hold_epoch + 1
      let _ = process.send_after(state.self, 180_000, HoldExpired(epoch))
      process.send(reply, Ok(Nil))
      actor.continue(
        Gate(
          ..state,
          held: True,
          hold_epoch: epoch,
          evidence: Evidence(
            ..state.evidence,
            requests: [],
            responses: [],
            submitted: [],
            acknowledged: [],
          ),
        ),
      )
    }
    Release(reply) -> {
      let outcome =
        check(
          state.active == None && state.pending != None,
          "Release requires a stopped old receiver and a pending attempt",
        )
      process.send(reply, outcome)
      case outcome {
        Error(_) -> actor.continue(state)
        Ok(Nil) -> actor.continue(open_pending(Gate(..state, held: False)))
      }
    }
    Inspect(reply) -> {
      process.send(reply, #(state.evidence, state.active != None))
      actor.continue(state)
    }
    Stop(reply) -> {
      let outcome = close_owned(state.active)
      process.demonitor_process(state.caller)
      process.send(reply, outcome)
      actor.stop()
    }
    Down(process.ProcessDown(monitor, _, _)) if monitor == state.caller -> {
      let outcome = close_owned(state.active)
      case outcome {
        Error(reason) -> io.println("long_gap cleanup: " <> reason)
        Ok(Nil) -> Nil
      }
      actor.stop()
    }
    Down(process.ProcessDown(monitor, _, _)) ->
      case state.active {
        Some(attempt) if attempt.monitor == monitor -> {
          let state = case attempt.notified {
            True -> state
            False -> {
              case attempt.channel {
                None ->
                  attempt.callbacks.on_fail(
                    "The native receiver exited unexpectedly",
                  )
                Some(_) ->
                  attempt.callbacks.on_close(
                    "The native receiver exited unexpectedly",
                  )
              }
              failed(state, "The native receiver exited unexpectedly")
            }
          }
          actor.continue(open_pending(Gate(..state, active: None)))
        }
        _ -> actor.continue(state)
      }
    Down(process.PortDown(_, _, _)) ->
      actor.continue(failed(
        state,
        "The gate received an unexpected port monitor",
      ))
    HoldExpired(epoch) if state.held && state.hold_epoch == epoch -> {
      case state.pending {
        Some(callbacks) ->
          callbacks.on_fail("The offline hold exceeded 180 seconds")
        None -> Nil
      }
      actor.continue(failed(
        Gate(..state, pending: None),
        "The offline hold exceeded 180 seconds",
      ))
    }
    Opened(id, channel) ->
      case state.active {
        Some(attempt) if attempt.id == id && !attempt.closing -> {
          let handle =
            runtime.TransportHandle(
              push: fn(event, payload) {
                process.send(state.self, Sent(id, event, payload))
                aquamarine.push(channel, event, payload)
                |> result.map_error(string.inspect)
              },
              close: fn() { process.send(state.self, Close(id)) },
              drop: fn() { process.send(state.self, Close(id)) },
            )
          attempt.callbacks.on_ready(handle)
          actor.continue(
            Gate(
              ..state,
              active: Some(Attempt(..attempt, channel: Some(channel))),
            ),
          )
        }
        _ -> {
          case aquamarine.close(channel) {
            Ok(Nil) -> actor.continue(state)
            Error(reason) ->
              actor.continue(failed(state, string.inspect(reason)))
          }
        }
      }
    Incoming(id, event, payload) ->
      case state.active {
        Some(attempt) if attempt.id == id -> {
          let state = observe(state, False, event, payload)
          attempt.callbacks.on_event(event, payload)
          actor.continue(state)
        }
        _ -> actor.continue(state)
      }
    Sent(id, event, payload) ->
      case state.active {
        Some(attempt) if attempt.id == id ->
          actor.continue(observe(state, True, event, payload))
        _ -> actor.continue(state)
      }
    Close(id) ->
      case state.active {
        Some(attempt) if attempt.id == id && !attempt.closing -> {
          let outcome = close_channel(attempt.channel)
          let _ = process.send_after(state.self, 5000, CloseExpired(id))
          let state = case outcome {
            Ok(Nil) -> state
            Error(reason) -> failed(state, reason)
          }
          actor.continue(
            Gate(..state, active: Some(Attempt(..attempt, closing: True))),
          )
        }
        _ -> actor.continue(state)
      }
    Ended(id, reason) ->
      case state.active {
        Some(attempt) if attempt.id == id && !attempt.notified -> {
          let state = case attempt.channel {
            None -> {
              attempt.callbacks.on_fail(reason)
              state
            }
            Some(_) -> {
              let state = case attempt.closing {
                True -> state
                False -> {
                  let outcome = close_channel(attempt.channel)
                  case outcome {
                    Ok(Nil) -> state
                    Error(error) -> failed(state, error)
                  }
                }
              }
              attempt.callbacks.on_close(reason)
              state
            }
          }
          actor.continue(
            Gate(..state, active: Some(Attempt(..attempt, notified: True))),
          )
        }
        _ -> actor.continue(state)
      }
    AttemptExpired(id) ->
      case state.active {
        Some(attempt) if attempt.id == id && attempt.channel == None -> {
          attempt.callbacks.on_fail("Native connect exceeded 10 seconds")
          let _ = stop_owner(attempt.owner)
          actor.continue(failed(
            Gate(..state, active: Some(Attempt(..attempt, notified: True))),
            "Native connect exceeded 10 seconds",
          ))
        }
        _ -> actor.continue(state)
      }
    CloseExpired(id) ->
      case state.active {
        Some(attempt) if attempt.id == id -> {
          let _ = stop_owner(attempt.owner)
          actor.continue(failed(
            state,
            "Old receiver did not exit within five seconds",
          ))
        }
        _ -> actor.continue(state)
      }
    HoldExpired(_) -> actor.continue(state)
  }
}

@target(erlang)
fn open_pending(state: Gate) -> Gate {
  case state.held, state.active, state.pending {
    False, None, Some(callbacks) -> {
      let id = state.next + 1
      let owner =
        process.spawn_unlinked(fn() {
          case
            aquamarine.connect(
              host: "127.0.0.1",
              port: 4000,
              path: "/socket/websocket?vsn=2.0.0",
              topic: state.topic,
              payload: json.object([#("token", json.string(state.token))]),
              codec: phoenix.codec(),
            )
          {
            Error(reason) ->
              process.send(state.self, Ended(id, string.inspect(reason)))
            Ok(channel) -> {
              process.send(state.self, Opened(id, channel))
              receive_frames(state.self, id, channel)
            }
          }
        })
      let monitor = process.monitor(owner)
      let _ = process.send_after(state.self, 10_000, AttemptExpired(id))
      Gate(
        ..state,
        next: id,
        pending: None,
        active: Some(Attempt(id, owner, monitor, callbacks, None, False, False)),
      )
    }
    _, _, _ -> state
  }
}

@target(erlang)
fn receive_frames(
  gate: Subject(GateMessage),
  id: Int,
  channel: Channel,
) -> Nil {
  case aquamarine.receive(channel) {
    Ok(frame) -> {
      process.send(
        gate,
        Incoming(id, frame.event, wire.dynamic_to_json(frame.payload)),
      )
      receive_frames(gate, id, channel)
    }
    Error(reason) -> process.send(gate, Ended(id, string.inspect(reason)))
  }
}

@target(erlang)
fn close_channel(channel: Option(Channel)) -> Result(Nil, String) {
  case channel {
    None -> Ok(Nil)
    Some(channel) ->
      aquamarine.close(channel) |> result.map_error(string.inspect)
  }
}

@target(erlang)
fn close_owned(active: Option(Attempt)) -> Result(Nil, String) {
  case active {
    None -> Ok(Nil)
    Some(attempt) -> {
      let outcome = case attempt.closing {
        True -> Ok(Nil)
        False -> close_channel(attempt.channel)
      }
      let stopped = stop_owner(attempt.owner)
      process.demonitor_process(attempt.monitor)
      use _ <- result.try(outcome)
      check(stopped, "Native receiver cleanup timed out")
    }
  }
}

@target(erlang)
fn failed(state: Gate, reason: String) -> Gate {
  case state.evidence.errors {
    [] -> io.println("long_gap transport: " <> reason)
    _ -> Nil
  }
  Gate(
    ..state,
    evidence: Evidence(
      ..state.evidence,
      errors: list.take([reason, ..state.evidence.errors], 4),
    ),
  )
}

@target(erlang)
fn observe(state: Gate, outbound: Bool, event: String, payload: Json) -> Gate {
  let outcome = observe_evidence(state.evidence, outbound, event, payload)
  case outcome {
    Ok(evidence) -> Gate(..state, evidence: evidence)
    Error(reason) -> failed(state, reason)
  }
}

@target(erlang)
fn observe_evidence(
  evidence: Evidence,
  outbound: Bool,
  event: String,
  payload: Json,
) -> Result(Evidence, String) {
  use _ <- result.try(check(
    list.length(evidence.clients) < 4
      && list.length(evidence.requests) < 16
      && list.length(evidence.responses) < 4096
      && list.length(evidence.submitted) < 2048
      && list.length(evidence.acknowledged) < 2048
      && list.length(evidence.leaves) < 32,
    "Transport evidence exceeded the bounded case budget",
  ))
  let text = json.to_string(payload)
  case outbound, event {
    False, "connect_document_success" -> {
      use connection <- result.try(
        json.parse(text, socket.connection_envelope_decoder())
        |> result.map_error(string.inspect),
      )
      use span <- result.try(message_span(connection.initial_messages))
      Ok(
        Evidence(
          ..evidence,
          clients: list.append(evidence.clients, [
            connection.handshake.client_id,
          ]),
          checkpoint: connection.handshake.checkpoint_sequence_number
            |> option.unwrap(0),
          initial: span,
        ),
      )
    }
    True, "requestOps" -> {
      use from <- result.try(
        json.parse(text, decode.field("from", decode.int, decode.success))
        |> result.map_error(string.inspect),
      )
      Ok(Evidence(..evidence, requests: [from, ..evidence.requests]))
    }
    True, "submitOp" -> {
      let decoder =
        decode.field(
          "messageBatches",
          decode.list(decode.list(socket.document_message_decoder())),
          decode.success,
        )
      use batches <- result.try(
        json.parse(text, decoder) |> result.map_error(string.inspect),
      )
      use names <- result.try(
        list.try_map(list.flatten(batches), fn(message) {
          names(wire.dynamic_to_json(message.contents))
        }),
      )
      Ok(
        Evidence(
          ..evidence,
          submitted: list.append(evidence.submitted, list.flatten(names)),
        ),
      )
    }
    False, "op" -> {
      use frame <- result.try(
        json.parse(text, socket.operation_envelopes_decoder())
        |> result.map_error(string.inspect),
      )
      use span <- result.try(message_span(frame.ops))
      use parsed <- result.try(
        list.try_map(frame.ops, fn(envelope) {
          let message = envelope.message
          case message.message_type {
            "leave" -> {
              use data <- result.try(option.to_result(
                message.data,
                "Missing leave payload",
              ))
              use client <- result.try(
                json.parse(data, decode.string)
                |> result.map_error(string.inspect),
              )
              Ok(#([client], []))
            }
            "op" ->
              case
                list.last(evidence.clients)
                == Ok(option.unwrap(message.client_id, ""))
              {
                False -> Ok(#([], []))
                True -> {
                  use names <- result.try(
                    names(wire.dynamic_to_json(message.contents)),
                  )
                  Ok(#([], names))
                }
              }
            _ -> Ok(#([], []))
          }
        }),
      )
      Ok(
        Evidence(
          ..evidence,
          responses: [span, ..evidence.responses],
          leaves: list.append(
            evidence.leaves,
            list.flat_map(parsed, fn(entry) { entry.0 }),
          ),
          acknowledged: list.append(
            evidence.acknowledged,
            list.flat_map(parsed, fn(entry) { entry.1 }),
          ),
        ),
      )
    }
    _, _ -> Ok(evidence)
  }
}

@target(erlang)
fn message_span(
  messages: List(wire.SequencedEnvelope),
) -> Result(Span, String) {
  case messages {
    [] -> Ok(Span(0, 0, 0))
    [first, ..] -> {
      let assert Ok(last) = list.last(messages)
      use _ <- result.try(check(
        list.all(
          list.index_map(messages, fn(message, index) {
            message.message.sequence_number
            == first.message.sequence_number + index
          }),
          fn(contiguous) { contiguous },
        ),
        "Recovery frame contains a noncontiguous sequence range",
      ))
      Ok(Span(
        list.length(messages),
        first.message.sequence_number,
        last.message.sequence_number,
      ))
    }
  }
}

@target(erlang)
fn names(contents: Json) -> Result(List(String), String) {
  use batch <- result.try(
    container.decode(contents, None) |> result.map_error(string.inspect),
  )
  list.try_map(batch.messages, fn(message) {
    case message.kind {
      container.ChannelOperation(container.Route("watershed", "root"), contents) -> {
        use mutation <- result.try(
          json.parse(json.to_string(contents), op.map_operation_decoder())
          |> result.map_error(string.inspect),
        )
        case mutation {
          map_kernel.Set(key, _) -> Ok("set:" <> key)
          map_kernel.Delete(key) -> Ok("delete:" <> key)
          _ -> Error("Unexpected map mutation")
        }
      }
      _ -> Error("Unexpected native map envelope")
    }
  })
}
