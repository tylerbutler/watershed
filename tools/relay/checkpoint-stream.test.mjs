import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import WebSocket from "ws";
import { startRelayServer } from "./server.mjs";

const room = "bounded-service";
const envelope = (from, session, message) =>
  JSON.stringify({ v: 1, room, from, session, message });
const supports = JSON.stringify({ type: "supports", checkpointRequests: true,
  state_chunks_v1: true, checkpoint_prefix_v1: true });

async function client(service, from) {
  const socket = new WebSocket(`ws://127.0.0.1:${service.port()}`);
  const frames = [];
  const waiting = [];
  const raw = [];
  let closed = false;
  socket.on("message", (data) => {
    raw.push(data.toString());
    const frame = JSON.parse(data.toString());
    if (waiting.length) waiting.shift().resolve(frame);
    else frames.push(frame);
  });
  socket.on("close", () => {
    closed = true;
    for (const waiter of waiting.splice(0)) waiter.reject(new Error("socket closed"));
  });
  const next = () => {
    if (frames.length) return Promise.resolve(frames.shift());
    if (closed) return Promise.reject(new Error("socket closed"));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("frame timeout")), 3000);
      waiting.push({
        resolve: (frame) => { clearTimeout(timer); resolve(frame); },
        reject: (error) => { clearTimeout(timer); reject(error); },
      });
    });
  };
  assert.equal((await next()).type, "connected");
  const session = `${from}-session`;
  socket.send(envelope(from, session, {
    type: "hello", compatibility: "stream-test/v1", root: "pnCounter", features: [],
  }));
  socket.send(supports);
  return { socket, session, next, raw };
}

test("durable large State replays as bounded ordered chunks before Synced", async () => {
  const directory = mkdtempSync(join(tmpdir(), "watershed-stream-"));
  const service = startRelayServer({ dataDir: directory });
  const clients = [];
  try {
    await service.listening;
    const publisher = await client(service, "publisher");
    clients.push(publisher);
    const payload = '{"type":"state","channels":[]}' + " ".repeat(300000);
    const bytes = Buffer.from(payload);
    const checksum = createHash("sha256").update(bytes).digest("hex");
    publisher.socket.send(JSON.stringify({
      type: "checkpointProof", publicationId: "publication", epoch: 1,
      digest: "a".repeat(64), upTo: 0, totalBytes: bytes.length, sha256: checksum,
    }));
    const count = Math.ceil(bytes.length / 16384);
    for (let index = 0; index < count; index++) {
      publisher.socket.send(envelope("publisher", publisher.session, {
        type: "stateChunk", transferId: "publication", index,
        totalChunks: count, totalBytes: bytes.length, chunkBytes: 16384,
        sha256: checksum, data: bytes.subarray(index * 16384, (index + 1) * 16384).toString("base64"),
      }));
    }
    let ready;
    do { ready = await publisher.next(); } while (ready.type !== "checkpointPrefixResult");
    assert.equal(ready.status, "published");
    assert.equal(service.lines(room).length, 1);
    const receiver = await client(service, "receiver");
    clients.push(receiver);
    receiver.socket.send(envelope("receiver", receiver.session, { type: "stateRequest" }));
    const pieces = [];
    let order;
    for (;;) {
      const frame = await receiver.next();
      if (frame.type === "synced") {
        assert.ok(frame.order >= order);
        break;
      }
      assert.equal(frame.type, "frame");
      const chunk = JSON.parse(frame.envelope).message;
      assert.equal(chunk.type, "stateChunk");
      assert.equal(chunk.index, pieces.length);
      order ??= frame.order;
      assert.equal(frame.order, order);
      pieces.push(Buffer.from(chunk.data, "base64"));
    }
    assert.deepEqual(Buffer.concat(pieces), bytes);
    for (const frame of receiver.raw) assert.ok(Buffer.byteLength(frame) <= 262144);
  } finally {
    for (const { socket } of clients) socket.terminate();
    await service.close();
    rmSync(directory, { recursive: true });
  }
});
