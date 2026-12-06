// Focused live case. Compile with `gleam build --target javascript`;
// run only after separate Floodgate and runtime admission.
import assert from "node:assert/strict";
import WS from "ws";

const sockets = new Set();
const closeDocuments = [];
const trace = { requests: [], responses: [], submissions: [], acknowledgements: [] };
let oldClient;
let newClient;
let s0;
let checkpoint;
let initial;
let oldLeave = false;
let resumed = false;
let cancelled = false;
let abort;

function record(name, values, limit = 4096) {
  assert(trace[name].length + values.length <= limit, `Exceeded ${name} evidence budget`);
  trace[name].push(...values);
}

function operations(payload) {
  const messages = Array.isArray(payload) ? payload : payload.op;
  assert(Array.isArray(messages), "Malformed op frame");
  return messages;
}

function mutations(contents) {
  if (contents.type === "groupedBatch") {
    assert(Array.isArray(contents.contents), "Malformed grouped batch");
    return contents.contents.flatMap((item) => mutations(item.contents));
  }
  assert.equal(contents.type, "component", "Unexpected native map envelope");
  const store = contents.contents;
  const message = store.contents;
  assert.equal(message.type, "op", "Unexpected datastore message");
  const channel = message.content;
  assert.equal(`${store.address}/${channel.address}`, "watershed/root");
  const operation = channel.contents;
  assert(["set", "delete"].includes(operation.type), "Unexpected map mutation");
  return [`${operation.type}:${operation.key}`];
}

function range(messages) {
  const sequence = messages.map((message) => message.sequenceNumber);
  assert(sequence.every(Number.isSafeInteger), "Invalid sequence number");
  assert(sequence.every((number, index) => index === 0 || number === sequence[index - 1] + 1),
    "Noncontiguous recovery response");
  return { count: sequence.length, first: sequence[0], last: sequence.at(-1) };
}

class ObservedWebSocket extends WS {
  constructor(...args) {
    super(...args);
    sockets.add(this);
    this.on("close", () => sockets.delete(this));
    this.on("message", (data) => {
      if (cancelled) return;
      try {
        const frame = JSON.parse(data.toString());
        assert(Array.isArray(frame) && frame.length === 5, "Malformed Phoenix frame");
        const [, , , event, payload] = frame;
        if (event === "connect_document_success" && this.user === "user-a") {
          if (!resumed) oldClient = payload.clientId;
          else {
            newClient = payload.clientId;
            checkpoint = payload.checkpointSequenceNumber;
            initial = range(payload.initialMessages);
          }
        }
        if (event !== "op") return;
        const messages = operations(payload);
        if (this.user === "user-b") {
          oldLeave ||= messages.some((message) => message.type === "leave"
            && (message.data === oldClient || message.data === JSON.stringify(oldClient)));
        }
        if (this.user !== "user-a") return;
        if (resumed) record("responses", [range(messages)]);
        for (const message of messages) {
          if (message.type === "op" && message.clientId === newClient) {
            record("acknowledgements", mutations(message.contents));
          }
        }
      } catch (error) {
        abort(error);
      }
    });
  }

  send(data, ...args) {
    try {
      const frame = JSON.parse(data.toString());
      if (frame[3] === "connect_document") this.user = frame[4].client.user.id;
    } catch (error) {
      abort(error);
    }
    return super.send(data, ...args);
  }
}

function observePush(event, text) {
  if (cancelled) return;
  try {
    const payload = JSON.parse(text);
    if (event === "requestOps" && resumed) record("requests", [payload.from], 16);
    if (event === "submitOp" && resumed) {
      for (const message of payload.messageBatches.flat()) {
        assert.equal(message.type, "op");
        record("submissions", mutations(message.contents));
      }
    }
  } catch (error) {
    abort(error);
  }
}

function stage(name, value) {
  console.log(`long_gap stage=${name} sn=${value}`);
  if (name === "offline-start") s0 = value;
  if (name === "resume") resumed = true;
  if (name === "before-probe") {
    assert(newClient && newClient !== oldClient, "Reconnect did not replace identity");
    assert(Number.isSafeInteger(checkpoint) && checkpoint - s0 > 1000);
    assert.equal(initial.count, 1000, "Handshake tail was not capped");
    assert(initial.first > s0 + 1 && initial.last === checkpoint);
    assert(value >= checkpoint, "Client did not reach reconnect checkpoint");
    assert(trace.requests.includes(s0), "No exclusive request from last-seen");
    assert(trace.responses.some((response) => response.count > 1000
      && response.first === s0 + 1 && response.last >= checkpoint),
    "No full in-band recovery response");
    const wanted = ["delete:base-delete", "set:local-early", "set:local-late"];
    assert.deepEqual([...trace.submissions].sort(), wanted);
    assert.deepEqual([...trace.acknowledgements].sort(), wanted);
  }
}

if (process.env.WATERSHED_INTEGRATION !== "1") {
  console.log("Skipped: set WATERSHED_INTEGRATION=1 for the focused live case");
} else {
  const previous = globalThis.WebSocket;
  globalThis.WebSocket = ObservedWebSocket;
  let watchdog;
  const failed = new Promise((_, reject) => {
    abort = (error) => {
      if (cancelled) return;
      cancelled = true;
      reject(error);
    };
    watchdog = setTimeout(() => abort(new Error("Long-gap watchdog expired after 240s")), 240_000);
  });
  try {
    const mod = await import("../build/dev/javascript/watershed/live_js.mjs");
    const passed = await Promise.race([
      mod.long_gap_reconnect(observePush, stage, () => oldLeave, () => Date.now(),
        (close) => {
          if (cancelled) close();
          else closeDocuments.push(close);
        }, () => cancelled),
      failed,
    ]);
    assert.equal(passed, true, "Long-gap runtime acceptance failed");
    console.log("LONG_GAP_JS_PASS", JSON.stringify({ s0, checkpoint, initial, ...trace }));
  } catch (error) {
    console.error("LONG_GAP_JS_FAIL", error, JSON.stringify({ s0, checkpoint, initial, ...trace }));
    process.exitCode = 1;
  } finally {
    cancelled = true;
    clearTimeout(watchdog);
    for (const close of closeDocuments) close();
    for (const socket of sockets) socket.terminate();
    globalThis.WebSocket = previous;
  }
}
