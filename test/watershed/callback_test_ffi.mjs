import assert from "node:assert/strict";

export function withReporter(fallback, work) {
  const previous = Object.getOwnPropertyDescriptor(globalThis, "reportError");
  const previousConsoleError = console.error;
  const errors = [];
  try {
    Object.defineProperty(globalThis, "reportError", {
      configurable: true,
      value: fallback ? undefined : (error) => errors.push(String(error)),
    });
    console.error = (error) => errors.push(String(error));
    return work(() => errors.length, () => errors.join("\n"));
  } finally {
    console.error = previousConsoleError;
    if (previous) Object.defineProperty(globalThis, "reportError", previous);
    else delete globalThis.reportError;
  }
}

export async function summaryOwnership(makeFixture, proposal, response) {
  const previousFetch = globalThis.fetch;
  const fixtures = [];
  let deferred;
  const flush = () => new Promise(setImmediate);
  globalThis.fetch = async (request) => {
    const url = new URL(request.url);
    assert.equal(url.origin, "https://summary.invalid");
    assert.equal(request.method, "POST");
    assert.match(url.pathname, /^\/repos\/default\/git\/(blobs|trees)$/);
    if (deferred) {
      const release = deferred;
      deferred = undefined;
      await new Promise((resolve, reject) => release({ resolve, reject }));
    }
    return new Response(JSON.stringify({ sha: "tree" }), { status: 201 });
  };
  const make = () => {
    const fixture = makeFixture();
    fixtures.push(fixture);
    fixture.connect("local", 0);
    return fixture;
  };
  const receive = (fixture, ...messages) =>
    fixture.receive(`[${messages.join(",")}]`);
  const start = async (fixture) => {
    const submitted = fixture.next_submission();
    const outcome = fixture.summarize();
    const wire = JSON.parse(await submitted);
    assert.equal(wire.messageBatches[0][0].clientSequenceNumber, 1);
    return { outcome, wire };
  };
  try {
    for (const peer of ["peer", ""]) {
      for (const accepted of [true, false]) {
        for (const localFirst of [true, false]) {
          const fixture = make();
          const { outcome } = await start(fixture);
          if (localFirst) {
            receive(fixture, proposal("local", 1), proposal(peer, 2),
              response(3, 2, !accepted));
          } else {
            receive(fixture, proposal(peer, 1), response(2, 1, !accepted));
          }
          assert.equal(fixture.pending(), true,
            "peer publication must not settle the local summary");
          if (!localFirst) receive(fixture, proposal("local", 3));
          receive(fixture, response(4, localFirst ? 1 : 3, accepted));
          assert.equal(fixture.pending(), false);
          assert.equal(await outcome, accepted ? "ok:published" : "error:rejected");
          fixture.close();
        }
      }
    }
    {
      const fixture = make();
      const { outcome } = await start(fixture);
      fixture.rejoin("new", 0);
      receive(fixture, proposal("local", 1), proposal("new", 2),
        response(3, 2, false));
      assert.equal(fixture.pending(), true);
      receive(fixture, response(4, 1, true));
      assert.equal(fixture.pending(), false);
      assert.equal(await outcome, "ok:published",
        "completion belongs to the originating author, not the current session");
      fixture.close();
    }
    {
      const fixture = make();
      const { outcome: old } = await start(fixture);
      fixture.disconnect();
      assert.match(await old, /^error:/);
      fixture.rejoin("new", 0);
      const { outcome } = await start(fixture);
      receive(fixture, proposal("new", 1), proposal("local", 2),
        response(3, 2, true));
      assert.equal(fixture.pending(), true);
      receive(fixture, response(4, 1, false));
      assert.equal(await outcome, "error:rejected");
      fixture.close();
    }
    for (const failUpload of [false, true]) {
      const fixture = make();
      const delayed = new Promise((resolve) => { deferred = resolve; });
      const old = fixture.summarize();
      const release = await delayed;
      fixture.disconnect();
      assert.match(await old, /^error:/);
      fixture.rejoin("new", 0);
      const { outcome } = await start(fixture);
      if (failUpload) release.reject(new Error("old upload failed"));
      else release.resolve();
      await flush();
      assert.equal(fixture.pending(), true,
        "an old upload completion must not settle the new attempt");
      receive(fixture, proposal("new", 1), response(2, 1, true));
      assert.equal(await outcome, "ok:published");
      fixture.close();
    }
    {
      const fixture = make();
      const delayed = new Promise((resolve) => { deferred = resolve; });
      const submitted = fixture.next_submission();
      const outcome = fixture.summarize();
      const release = await delayed;
      fixture.rejoin("new", 0);
      release.resolve();
      const result = await Promise.race([
        outcome,
        submitted.then(() => assert.fail("old upload submitted in the new session")),
      ]);
      assert.match(result, /^error:/,
        "an upload must not submit under a replacement session");
      fixture.close();
    }
    console.log("PASS summary ownership: peers, outcomes, sessions, late uploads");
  } finally {
    for (const fixture of fixtures) fixture.close();
    globalThis.fetch = previousFetch;
  }
}
