import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { Ok, toList } from "../../build/dev/javascript/prelude.mjs";
import { EgressFrame, EgressState, EgressClose, Frame, server_to_string } from "../../build/dev/javascript/watershed/watershed/crdt_relay.mjs";
import { outgoing } from "../../build/dev/javascript/watershed/watershed/crdt_state_transfer.mjs";
import { newWriter, enqueue, remove, stop } from "../../build/dev/javascript/watershed/watershed/crdt_relay_egress_ffi.mjs";
import * as core from "../../build/dev/javascript/watershed/watershed/crdt_core.mjs";
import * as relay from "../../build/dev/javascript/watershed/watershed/crdt_relay.mjs";
import * as p2p from "../../build/dev/javascript/watershed/watershed/p2p.mjs";
import { performEffects } from "./effects.mjs";

function source(id, size = 2000) {
  const payload = '{"type":"state","channels":[]}' + " ".repeat(size - 30);
  const result = outgoing("room", "alpha", "session", payload, id,
    createHash("sha256").update(payload).digest("hex"));
  assert.ok(result.isOk());
  return result[0];
}

function fixture() {
  let time = 0;
  let next = 0;
  const timers = new Map();
  const frames = [];
  const closed = [];
  const queue = new Map();
  const writer = newWriter(
    (connection, payload) => { frames.push({ connection, payload, time }); return true; },
    (connection) => new Ok(queue.get(connection) ?? 0),
    (connection, reason) => closed.push({ connection, reason }),
    () => time,
    (action, delay) => {
      const id = ++next;
      timers.set(id, { action, at: time + delay });
      return () => timers.delete(id);
    },
    4194304,
  );
  const advance = (milliseconds) => {
    const end = time + milliseconds;
    for (;;) {
      const due = [...timers.entries()].filter(([, timer]) => timer.at <= end)
        .sort((a, b) => a[1].at - b[1].at)[0];
      if (!due) break;
      time = due[1].at;
      timers.delete(due[0]);
      due[1].action();
    }
    time = end;
  };
  return { writer, frames, closed, queue, advance, timers };
}

function candidate() {
  const document = core.new$(core.config(
    "room", "effects-test/v1", "alpha", "alpha-session",
    p2p.kind_init(p2p.pn_counter_root()),
  ));
  assert.ok(document.isOk());
  const doc = document[0];
  const hello = core.encode(doc, core.hello_message(doc));
  assert.ok(hello.isOk());
  let current = relay.handle_frame(relay.new_relay(), 1, hello[0])[0];
  current = relay.handle_frame(current, 1, JSON.stringify({
    type: "supports", checkpointRequests: true,
    state_chunks_v1: true, checkpoint_prefix_v1: true,
  }))[0];
  const state = core.state_message(doc);
  assert.ok(state.isOk());
  const envelope = core.encode(doc, state[0]);
  assert.ok(envelope.isOk());
  const payload = JSON.stringify(JSON.parse(envelope[0]).message);
  const digest = core.digest(doc);
  assert.ok(digest.isOk());
  current = relay.handle_frame(current, 1, JSON.stringify({
    type: "checkpointProof", publicationId: "alpha-session:1", epoch: 1,
    digest: digest[0], upTo: 0, totalBytes: Buffer.byteLength(payload),
    sha256: createHash("sha256").update(payload).digest("hex"),
  }))[0];
  const [next, actions] = relay.handle_frame(current, 1, envelope[0]);
  assert.notDeepEqual(relay.replayable(next, "room"), relay.replayable(current, "room"));
  assert.ok([...relay.render_storage(actions)].length > 0);
  return { current, next, actions };
}

test("failed candidate storage keeps the old relay and cancels egress without a receipt", () => {
  const f = fixture();
  const { current, next, actions } = candidate();
  let memory = current;
  let writes = 0;
  let expiries = 0;
  const failures = [];
  const failure = new Error("injected durable append failure");
  f.queue.set(1, 131072);
  enqueue(f.writer, toList([new EgressState(1, 1, source("prior"))]));
  assert.ok(f.timers.size > 0);
  const store = {
    storage(received) {
      assert.equal(received, actions);
      throw failure;
    },
    write(value) { writes += 1; memory = value; },
  };
  assert.throws(() => performEffects(
    store, next, actions,
    (error) => { failures.push(error); stop(f.writer); },
    (value) => enqueue(f.writer, relay.render_egress(value)),
    () => { expiries += 1; },
  ), (error) => error === failure);
  assert.equal(memory, current);
  assert.equal(writes, 0);
  assert.equal(expiries, 0);
  assert.deepEqual(failures, [failure]);
  f.queue.set(1, 0);
  f.advance(30000);
  assert.deepEqual(f.frames, []);
  assert.equal(f.timers.size, 0);
});

test("candidate storage precedes memory, publication receipt, and expiry scheduling", () => {
  const f = fixture();
  const { current, next, actions } = candidate();
  let memory = current;
  const order = [];
  performEffects(
    {
      storage(received) { assert.equal(received, actions); order.push("storage"); },
      write(value) { memory = value; order.push("memory"); },
    },
    next, actions,
    (error) => { throw error; },
    (value) => {
      assert.equal(memory, next);
      order.push("egress");
      enqueue(f.writer, relay.render_egress(value));
    },
    () => { order.push("expiry"); },
  );
  assert.deepEqual(order, ["storage", "memory", "egress", "expiry"]);
  assert.ok(f.frames.length > 0);
  stop(f.writer);
});

test("successive short State streams remain paced before their final receipt", () => {
  const f = fixture();
  enqueue(f.writer, toList([
    new EgressState(1, 1, source("one")),
    new EgressState(1, 2, source("two")),
    new EgressFrame(1, '{"type":"synced","order":2}'),
  ]));
  assert.equal(f.frames.length, 1);
  f.advance(10);
  assert.equal(f.frames.length, 3);
  assert.equal(JSON.parse(f.frames[2].payload).type, "synced");
  assert.equal(f.frames[1].time, 10);
  stop(f.writer);
});

test("ordinary envelopes keep their separate escaped-wrapper allowance", () => {
  const f = fixture();
  const envelope = JSON.stringify({ v: 1, room: "room", from: "alpha", session: "session",
    message: { type: "state", channels: [] }, padding: '"'.repeat(90000) });
  assert.ok(Buffer.byteLength(envelope) <= 262144);
  const payload = server_to_string(new Frame(1, envelope));
  assert.ok(Buffer.byteLength(payload) > 262144);
  assert.ok(Buffer.byteLength(payload) <= 1572919);
  enqueue(f.writer, toList([new EgressFrame(1, payload)]));
  assert.deepEqual(f.closed, []);
  assert.equal(f.frames[0].payload, payload);
  assert.equal(f.timers.size, 0);
});

test("close retires paused State immediately and releases its byte reservation", () => {
  const f = fixture();
  f.queue.set(1, 131072);
  enqueue(f.writer, toList([
    new EgressState(1, 1, source("closed-first", 16777216)),
    new EgressState(1, 2, source("closed-second", 16777216)),
    new EgressFrame(1, '{"type":"synced","order":2}'),
  ]));
  assert.equal(f.timers.size, 1);
  enqueue(f.writer, toList([new EgressClose(1, "malformed")]));
  assert.deepEqual(f.closed, [{ connection: 1, reason: "malformed" }]);
  assert.equal(f.timers.size, 0);
  f.queue.set(1, 0);
  f.advance(30000);
  assert.deepEqual(f.frames, []);
  enqueue(f.writer, toList([new EgressState(2, 3, source("after-close"))]));
  assert.equal(f.frames.length, 1);
  assert.equal(f.frames[0].connection, 2);
  assert.equal(f.closed.length, 1);
  stop(f.writer);
});

test("close preserves its final refusal but drops the canceled stream's success", () => {
  const f = fixture();
  f.queue.set(1, 131072);
  enqueue(f.writer, toList([
    new EgressState(1, 1, source("refused", 20000)),
    new EgressFrame(1, '{"type":"synced","order":1}'),
  ]));
  const refusal = '{"type":"error","reason":"malformed","detail":"invalid chunk"}';
  enqueue(f.writer, toList([
    new EgressFrame(1, refusal),
    new EgressClose(1, "malformed"),
    new EgressFrame(1, '{"type":"synced","order":2}'),
  ]));
  assert.deepEqual(f.frames.map((frame) => frame.payload), [refusal]);
  assert.deepEqual(f.closed, [{ connection: 1, reason: "malformed" }]);
  assert.equal(f.timers.size, 0);
  f.queue.set(1, 0);
  f.advance(30000);
  assert.equal(f.frames.length, 1);
});

test("a closing batch never starts its State or emits dependent success", () => {
  const f = fixture();
  f.queue.set(1, 131072);
  enqueue(f.writer, toList([
    new EgressState(1, 1, source("same-batch", 20000)),
    new EgressFrame(1, '{"type":"synced","order":1}'),
    new EgressClose(1, "malformed"),
  ]));
  assert.deepEqual(f.closed, [{ connection: 1, reason: "malformed" }]);
  assert.equal(f.timers.size, 0);
  f.queue.set(1, 0);
  f.advance(30000);
  assert.deepEqual(f.frames, []);
});

test("high actual queue pauses State, drain resumes it, and expiry sends no success", () => {
  const f = fixture();
  f.queue.set(1, 131072);
  enqueue(f.writer, toList([
    new EgressState(1, 1, source("paused", 20000)),
    new EgressFrame(1, '{"type":"synced","order":1}'),
  ]));
  f.advance(100);
  assert.equal(f.frames.length, 0);
  f.queue.set(1, 0);
  f.advance(20);
  assert.equal(f.frames.length, 3);
  assert.equal(JSON.parse(f.frames[2].payload).type, "synced");

  f.queue.set(2, 131072);
  enqueue(f.writer, toList([
    new EgressState(2, 2, source("expires")),
    new EgressFrame(2, '{"type":"synced","order":2}'),
  ]));
  f.advance(30000);
  assert.deepEqual(f.closed, [{ connection: 2, reason: "stateTransferTimeout" }]);
  assert.equal(f.frames.filter((frame) => frame.connection === 2).length, 0);
  assert.equal(f.timers.size, 0);
});

test("a queued State receives its full deadline after the preceding stream", () => {
  const f = fixture();
  f.queue.set(1, 131072);
  enqueue(f.writer, toList([
    new EgressState(1, 1, source("deadline-first", 200000)),
    new EgressState(1, 2, source("deadline-second", 200000)),
    new EgressFrame(1, '{"type":"synced","order":2}'),
  ]));
  f.advance(29800);
  assert.deepEqual(f.frames, []);
  f.queue.set(1, 0);
  f.advance(500);
  assert.deepEqual(f.closed, []);
  assert.equal(f.frames.filter((frame) => JSON.parse(frame.payload).order === 1).length, 13);
  assert.equal(f.frames.filter((frame) => JSON.parse(frame.payload).type === "frame"
    && JSON.parse(frame.payload).order === 2).length, 13);
  assert.equal(JSON.parse(f.frames.at(-1).payload).type, "synced");
  assert.equal(f.timers.size, 0);
  stop(f.writer);
});

test("64 readers share the byte reservation and cancellation releases capacity", () => {
  const f = fixture();
  const first = source("shared", 16777216);
  const second = source("second", 16777216);
  const small = source("small");
  enqueue(f.writer, toList([
    ...Array.from({ length: 64 }, (_, index) => new EgressState(index + 1, 1, first)),
    new EgressState(65, 2, second),
    new EgressState(66, 3, small),
  ]));
  assert.equal(f.frames.length, 65);
  assert.deepEqual(f.closed, [{ connection: 66, reason: "stateTransferCapacity" }]);
  for (let connection = 1; connection <= 65; connection++) remove(f.writer, connection);
  enqueue(f.writer, toList([new EgressState(67, 3, small)]));
  assert.equal(f.frames.at(-1).connection, 67);
  f.advance(30000);
  assert.equal(f.frames.length, 66);
  assert.equal(f.timers.size, 0);
  stop(f.writer);
});
