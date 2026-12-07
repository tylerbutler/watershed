import { EgressFrame, EgressState, EgressClose, stream_frame, max_server_frame_bytes } from "./crdt_relay.mjs";
import { outgoing_total, outgoing_count, outgoing_id, prepare_outgoing,
  max_reserved_bytes, max_relay_chunks, transfer_timeout, paced_queue_bytes } from "./crdt_state_transfer.mjs";

const frameLimit = max_server_frame_bytes();
const reservationLimit = max_reserved_bytes;
const chunkLimit = max_relay_chunks;
const deadline = transfer_timeout;
const width = paced_queue_bytes;
const encoder = new TextEncoder();

export function newWriter(send, queued, close, now, schedule, maxBuffered) {
  if (!Number.isSafeInteger(maxBuffered) || maxBuffered <= 0) {
    throw new Error("relay egress needs a positive safe buffer limit");
  }
  return { send, queued, close, now, schedule, maxBuffered,
    connections: new Map(), sources: new Map(), bytes: 0, chunks: 0, stopped: false };
}

function release(writer, item) {
  if (!item.shared) return;
  const shared = item.shared;
  item.shared = null;
  shared.readers -= 1;
  if (shared.readers === 0) {
    writer.sources.delete(shared.id);
    writer.bytes -= shared.bytes;
    writer.chunks -= shared.chunks;
  }
}

export function remove(writer, connection) {
  const state = writer.connections.get(connection);
  if (!state) return;
  writer.connections.delete(connection);
  state.cancel?.();
  for (const item of state.queue) release(writer, item);
}

export function stop(writer) {
  writer.stopped = true;
  for (const connection of [...writer.connections.keys()]) remove(writer, connection);
}

function fail(writer, connection, reason) {
  remove(writer, connection);
  writer.close(connection, reason);
}

function queued(writer, connection) {
  const result = writer.queued(connection);
  if (!result.isOk() || !Number.isSafeInteger(result[0]) || result[0] < 0) {
    fail(writer, connection, "queueUnavailable");
    return null;
  }
  return result[0];
}

function arm(writer, connection, state) {
  if (state.cancel || writer.connections.get(connection) !== state) return;
  state.cancel = writer.schedule(() => {
    state.cancel = null;
    pump(writer, connection, state);
  }, 10);
}

function pump(writer, connection, state) {
  if (state.pumping || writer.connections.get(connection) !== state) return;
  state.pumping = true;
  try {
    while (state.queue.length && writer.connections.get(connection) === state) {
      const item = state.queue[0];
      if (item.close !== undefined) {
        fail(writer, connection, item.close);
        return;
      }
      if (item.shared && item.started === null) item.started = writer.now();
      if (item.shared && writer.now() - item.started >= deadline) {
        fail(writer, connection, "stateTransferTimeout");
        return;
      }
      if (item.shared && writer.now() < state.nextChunkAt) {
        arm(writer, connection, state);
        return;
      }
      const held = queued(writer, connection);
      if (held === null) return;
      let payload = item.payload;
      if (item.shared) {
        if (held >= Math.min(width, writer.maxBuffered)) {
          arm(writer, connection, state);
          return;
        }
        if (payload === undefined) {
          const rendered = stream_frame(item.shared.prepared, item.order, item.index);
          if (!rendered.isOk()) {
            fail(writer, connection, rendered[0]);
            return;
          }
          payload = rendered[0];
          item.payload = payload;
        }
      }
      const bytes = encoder.encode(payload).byteLength;
      if (bytes > frameLimit || bytes > writer.maxBuffered) {
        fail(writer, connection, "oversizeEgress");
        return;
      }
      if (held + bytes > (item.shared ? Math.min(width, writer.maxBuffered) : writer.maxBuffered)) {
        if (item.shared) arm(writer, connection, state);
        else fail(writer, connection, "slowConsumer");
        return;
      }
      const streamed = Boolean(item.shared);
      if (streamed) {
        state.nextChunkAt = writer.now() + 10;
        item.payload = undefined;
        item.index += 1;
        if (item.index === item.shared.chunks) {
          state.queue.shift();
          release(writer, item);
        }
      } else {
        state.queue.shift();
        state.bytes -= bytes;
      }
      if (!writer.send(connection, payload)) {
        fail(writer, connection, "writeFailed");
        return;
      }
      if (writer.connections.get(connection) !== state) return;
      if (streamed && item.shared) {
        arm(writer, connection, state);
        return;
      }
    }
    if (state.queue.length === 0 && writer.connections.get(connection) === state) {
      if (writer.now() < state.nextChunkAt) arm(writer, connection, state);
      else remove(writer, connection);
    }
  } finally {
    state.pumping = false;
  }
}

export function enqueue(writer, actions) {
  if (writer.stopped) return;
  const closing = new Set();
  for (const action of actions) {
    if (action instanceof EgressClose) closing.add(action.connection);
  }
  for (const connection of closing) remove(writer, connection);
  const touched = new Map();
  const failed = new Set();
  const canceledStreams = new Set();
  // Admit the batch before pumping, so fan-out shares one immutable payload.
  for (const action of actions) {
    const connection = action.connection;
    if (failed.has(connection)) continue;
    if (action instanceof EgressState && closing.has(connection)) {
      canceledStreams.add(connection);
      continue;
    }
    // A stream's queued suffix cannot report success after its cancellation.
    if (action instanceof EgressFrame && canceledStreams.has(connection)) continue;
    let state = writer.connections.get(connection);
    if (!state) {
      state = { queue: [], bytes: 0, cancel: null, pumping: false, nextChunkAt: 0 };
      writer.connections.set(connection, state);
    }
    const reject = (reason) => {
      failed.add(connection);
      touched.delete(connection);
      fail(writer, connection, reason);
    };
    if (action instanceof EgressClose) {
      state.queue.push({ close: action.reason });
      failed.add(connection);
    } else if (action instanceof EgressFrame) {
      const bytes = encoder.encode(action.payload).byteLength;
      if (bytes > frameLimit || state.bytes + bytes > writer.maxBuffered) {
        reject("slowConsumer");
        continue;
      }
      state.bytes += bytes;
      state.queue.push({ payload: action.payload });
    } else if (action instanceof EgressState) {
      const id = outgoing_id(action.source);
      let shared = writer.sources.get(id);
      if (shared && shared.source !== action.source) {
        reject("stateTransferIdentityConflict");
        continue;
      }
      if (!shared) {
        const bytes = outgoing_total(action.source);
        const chunks = outgoing_count(action.source);
        if (writer.bytes + bytes > reservationLimit || writer.chunks + chunks > chunkLimit) {
          reject("stateTransferCapacity");
          continue;
        }
        shared = { id, source: action.source, bytes, chunks, readers: 0,
          prepared: prepare_outgoing(action.source) };
        writer.sources.set(id, shared);
        writer.bytes += bytes;
        writer.chunks += chunks;
      }
      // Repeated state requests cannot accumulate unbounded descriptors.
      if (state.queue.filter((item) => item.shared).length >= chunkLimit) {
        if (shared.readers === 0) {
          writer.sources.delete(id);
          writer.bytes -= shared.bytes;
          writer.chunks -= shared.chunks;
        }
        reject("stateTransferCapacity");
        continue;
      }
      shared.readers += 1;
      state.queue.push({ shared, order: action.order, index: 0, started: null });
    } else {
      throw new Error("unknown relay egress action");
    }
    touched.set(connection, state);
  }
  for (const [connection, state] of touched) {
    if (!state.cancel) pump(writer, connection, state);
  }
}
