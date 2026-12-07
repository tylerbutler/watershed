import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

test("Phoenix join failures close the initial attempt, successful joins still repeat", async () => {
  const source = await readFile(new URL("../../src/watershed/transport_ffi.mjs", import.meta.url), "utf8");
  for (const terminal of ["error", "timeout", "close"]) {
    const hooks = {};
    let closeChannel;
    let channel;
    class Socket {
      connect() {}
      channel() {
        return channel = {
          socket: this,
          on() {},
          onClose(action) { closeChannel = action; },
          onError(action) { this.error = action; },
          join() {
            return { receive(kind, action) { hooks[kind] = action; return this; } };
          },
        };
      }
    }
    const phoenix = new vm.SyntheticModule(["Socket"], function () {
      this.setExport("Socket", Socket);
    });
    await phoenix.link(() => {});
    await phoenix.evaluate();
    const module = new vm.SourceTextModule(source, {
      importModuleDynamically: async () => phoenix,
    });
    await module.link(() => {});
    await module.evaluate();
    let joins = 0;
    let closes = 0;
    module.namespace.connect("ws://fixture", "document", "{}", () => {},
      () => { joins++; }, () => { closes++; });
    if (terminal === "close") closeChannel();
    else {
      assert.equal(typeof hooks[terminal], "function", `${terminal} must be wired`);
      hooks[terminal]({});
    }
    assert.equal(closes, 1);
    hooks.ok();
    hooks.ok();
    assert.equal(joins, 2, "automatic successful rejoin must retain its hook");
    channel.error();
    assert.equal(closes, 2);
  }
});
