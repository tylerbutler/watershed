import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

async function fixture() {
  const timers = new Map();
  const sockets = [];
  const pools = [];
  let nextTimer = 0;
  class WebSocket {
    constructor() { sockets.push(this); this.readyState = 0; this.sent = []; }
    send(payload) { this.sent.push(payload); }
    close() { this.closed = true; this.onclose?.({ code: 1000 }); }
  }

  const context = vm.createContext({
    WebSocket, TextEncoder, TextDecoder, console, URL,
    setTimeout(action) { timers.set(++nextTimer, action); return nextTimer; },
    clearTimeout(id) { timers.delete(id); },
    reportError(error) { throw error; },
  });
  const modules = new Map();
  const load = async (url) => {
    if (modules.has(url)) return modules.get(url);
    const module = new vm.SourceTextModule(await readFile(new URL(url), "utf8"), {
      context, identifier: url,
      importModuleDynamically: async () => { throw new Error("optional peer absent"); },
    });
    modules.set(url, module);
    return module;
  };
  const link = (specifier, parent) => load(new URL(specifier, parent.identifier).href);
  const root = new URL("../../build/dev/javascript/", import.meta.url);
  const prelude = await load(new URL("prelude.mjs", root).href);
  await prelude.link(link);
  await prelude.evaluate();
  const native = new vm.SyntheticModule(["openPool", "publish", "closePool", "retirePool"], function () {
    this.setExport("openPool", (_relays, _room, receive, ready, failure) => {
      const pool = { receive, ready, failure, writes: [], closed: false };
      pools.push(pool);
      return new prelude.namespace.Ok(pool);
    });
    this.setExport("publish", (pool, raw) => { pool.writes.push(raw); });
    this.setExport("closePool", (pool) => { pool.gracefulClose = true; });
    this.setExport("retirePool", (pool) => { pool.closed = true; });
  }, { context });
  modules.set(new URL("watershed/watershed/nostr_signaling_ffi.mjs", root).href, native);
  const crdt = await load(new URL("watershed/watershed/crdt_signaling_js.mjs", root).href);
  await crdt.link(link);
  await crdt.evaluate();
  const nostr = await load(new URL("watershed/watershed/nostr_signaling_js.mjs", root).href);
  await nostr.link(link);
  await nostr.evaluate();
  const p2p = modules.get(new URL("watershed/watershed/p2p_transport_js.mjs", root).href).namespace;
  return { crdt: crdt.namespace, nostr: nostr.namespace, p2p, sockets, pools, timers,
    expire() {
      const due = [...timers.values()];
      timers.clear();
      for (const action of due) action();
    },
  };
}

test("Nostr native retirement does not wait for pending crypto", async () => {
  const sockets = [];
  class WebSocket {
    constructor() { sockets.push(this); }
    close() { this.closed = true; }
  }
  const root = new URL("../../build/dev/javascript/", import.meta.url);
  const { Ok, Error: GleamError } = await import(new URL("prelude.mjs", root));
  const context = vm.createContext({
    WebSocket, TextEncoder, TextDecoder,
    crypto: { subtle: { digest: () => new Promise(() => {}) } },
  });
  const prelude = new vm.SyntheticModule(["Ok", "Error"], function () {
    this.setExport("Ok", Ok);
    this.setExport("Error", GleamError);
  }, { context });
  const signing = new vm.SyntheticModule(["generateSecretKey", "finalizeEvent"], function () {
    this.setExport("generateSecretKey", () => new Uint8Array(32));
    this.setExport("finalizeEvent", () => { throw new Error("must not finish publishing"); });
  }, { context });
  await signing.link(() => {});
  await signing.evaluate();
  const source = await readFile(new URL("../../src/watershed/nostr_signaling_ffi.mjs", import.meta.url), "utf8");
  const module = new vm.SourceTextModule(source, {
    context, importModuleDynamically: async () => signing,
  });
  await module.link(() => prelude);
  await module.evaluate();
  const result = module.namespace.openPool({ toArray: () => ["ws://fixture"] },
    "room", () => {}, () => {}, () => {});
  const pool = result[0];
  module.namespace.publish(pool, "hello");
  await Promise.resolve();
  module.namespace.retirePool(pool);
  assert.equal(sockets[0].closed, true, "resource retirement cannot wait for crypto");
  assert.equal(pool.closed, true);
});

test("Nostr normal leave preserves the queued bye through graceful close", async () => {
  const f = await fixture();
  const adapter = f.nostr.nostr_signaling_with_timing([], () => {}, 20, 10);
  const joined = adapter.join("room", "local", () => {});
  assert.equal(joined.isOk(), true);
  adapter.leave(joined[0]);
  assert.equal(JSON.parse(f.pools[0].writes.at(-1)).t, "bye");
  assert.equal(f.pools[0].gracefulClose, true);
  assert.equal(f.pools[0].closed, false, "normal leave must allow the queued bye to flush");
  assert.equal(f.timers.size, 0);
});

for (const kind of ["crdt", "nostr"]) {
  test(`${kind} signaling timeout retires resources and ignores late callbacks`, async () => {
    const f = await fixture();
    const signals = [];
    const failures = [];
    const adapter = kind === "crdt"
      ? f.crdt.websocket_signaling_with_timeout("ws://fixture", (error) => failures.push(error), 10)
      : f.nostr.nostr_signaling_with_timing([], (error) => failures.push(error), 20, 10);
    const joined = adapter.join("room", "local", (signal) => signals.push(signal));
    assert.equal(joined.isOk(), true);
    const resource = kind === "crdt" ? f.sockets[0] : f.pools[0];
    f.expire();
    assert.equal(resource.closed, true, "timeout must retire the underlying resource");
    assert.equal(signals.length, 1);
    assert.equal(failures.length, 1);
    if (kind === "crdt") {
      resource.onopen();
      resource.onmessage({ data: '{"type":"joined","room":"room","peer":"local","peers":["late"]}' });
      resource.onerror();
      assert.equal(resource.sent.length, 0, "queued join must not flush after timeout");
    } else {
      resource.ready();
      resource.receive('{"type":"hello","from":"late"}');
      resource.failure("late failure");
    }
    adapter.send(joined[0], "late", new f.p2p.Candidate("{}"));
    adapter.leave(joined[0]);
    assert.equal(signals.length, 1, "late frames must not change membership");
    assert.equal(failures.length, 1);
    assert.equal(f.timers.size, 0);
  });
}
