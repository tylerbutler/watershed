import assert from "node:assert/strict";

export function presenceSubscriptionCount(runtime) {
  return Array.from(runtime.cell.value.presence_subscribers).length
    + Array.from(runtime.cell.value.ripple_subscribers).length;
}

export function ephemeralTraversalSteps(runtime, work) {
  const nodes = [];
  for (const list of [
    runtime.cell.value.presence_subscribers,
    runtime.cell.value.ripple_subscribers,
  ]) {
    for (let node = list; Object.hasOwn(node, "tail"); node = node.tail) {
      nodes.push([node, Object.getOwnPropertyDescriptor(node, "tail")]);
    }
  }
  let steps = 0;
  try {
    for (const [node, descriptor] of nodes) {
      Object.defineProperty(node, "tail", {
        configurable: true,
        get() {
          steps++;
          return descriptor.value;
        },
      });
    }
    work();
    return steps;
  } finally {
    for (const [node, descriptor] of nodes) {
      Object.defineProperty(node, "tail", descriptor);
    }
  }
}

export function subscriberCount(runtime) {
  const subscribers = runtime.cell.value.subscribers;
  assert.equal(typeof subscribers?.[Symbol.iterator], "function",
    "subscriberCount requires the actual document runtime registry");
  return Array.from(subscribers).length;
}

export function operationActive(runtime) {
  const active = runtime.state.value.operation_active;
  assert.equal(typeof active, "boolean",
    "operationActive requires the actual component runtime state");
  return active;
}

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

export async function summaryAttachmentOrdering(makeFixture) {
  const previousFetch = globalThis.fetch;
  let release;
  let fixture;
  let closed = false;
  const uploading = new Promise((resolve) => { release = resolve; });
  let finishUpload;
  const uploadGate = new Promise((resolve) => { finishUpload = resolve; });
  let deadlineTimer;
  const deadline = new Promise((_, reject) => {
    deadlineTimer = setTimeout(() => {
      reject(new Error("summary attachment ordering timed out"));
    }, 5_000);
  });
  const bounded = (work) => Promise.race([work, deadline]);
  globalThis.fetch = async (request) => {
    const url = new URL(request.url);
    assert.equal(url.origin, "https://summary.invalid");
    assert.equal(request.method, "POST");
    assert.match(url.pathname, /^\/repos\/default\/git\/(blobs|trees)$/);
    release();
    await bounded(uploadGate);
    if (closed) throw new Error("summary attachment ordering fixture closed");
    return new Response(JSON.stringify({ sha: "tree" }), { status: 201 });
  };
  const operations = () =>
    Array.from(fixture.submissions()).flatMap((raw) =>
      JSON.parse(raw).messageBatches.flat());
  try {
    fixture = makeFixture();
    fixture.connect("local", 0);
    const outcome = fixture.summarize();
    await bounded(uploading);
    fixture.attach();
    fixture.edit();
    assert.equal(operations().length, 0, "the scheduler must hold the attachment burst");
    const submission = fixture.next_submission();
    finishUpload();
    await bounded(submission);
    const submitted = operations();
    assert.deepEqual(submitted.map((operation) => operation.type), ["op", "summarize"],
      "the attachment batch must precede the summary proposal");
    assert.ok(submitted[0].clientSequenceNumber < submitted[1].clientSequenceNumber);
    const batch = submitted[0].contents;
    assert.equal(batch.type, "groupedBatch");
    const attachment = batch.contents[0].contents;
    assert.equal(attachment.type, "component");
    assert.equal(attachment.contents.address, "watershed");
    assert.equal(attachment.contents.contents.type, "attach");
    assert.equal(submitted[1].referenceSequenceNumber, 0,
      "the proposal must still reference the captured snapshot");
    const next = fixture.next_sequence();
    fixture.flush();
    assert.equal(operations().length, 2, "the scheduled flush must not resend the batch");
    assert.deepEqual(fixture.next_sequence(), next, "the scheduled flush must not rewind CSN");
    fixture.edit();
    const after = operations().at(-1);
    assert.equal(after.type, "op");
    assert.ok(after.clientSequenceNumber > submitted[1].clientSequenceNumber,
      "the next edit must not reuse the summary proposal's CSN");
    fixture.close();
    assert.match(await bounded(outcome), /^error:/);
    console.log("PASS summary attachment ordering: upload, deferred flush, next edit");
  } finally {
    clearTimeout(deadlineTimer);
    closed = true;
    finishUpload();
    try {
      if (fixture) fixture.close();
    } finally {
      globalThis.fetch = previousFetch;
    }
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
    for (const duringUpload of [false, true]) {
      const fixture = make();
      let release;
      let old;
      if (duringUpload) {
        const delayed = new Promise((resolve) => { deferred = resolve; });
        old = fixture.summarize();
        release = await delayed;
      } else {
        ({ outcome: old } = await start(fixture));
        receive(fixture, proposal("local", 1));
      }
      const beforeTimeout = fixture.since_summary();
      fixture.advance(8999);
      assert.equal(fixture.pending(), true);
      fixture.advance(1);
      assert.equal(fixture.pending(), false, "deadline must release the attempt slot");
      assert.match(await old, /^error:.*timed out/);
      assert.equal(fixture.since_summary(), beforeTimeout,
        "expiry itself must leave the checkpoint unchanged");
      const submitted = fixture.next_submission();
      const next = fixture.summarize();
      const wire = JSON.parse(await submitted);
      if (release) {
        release.resolve();
        await flush();
      } else {
        receive(fixture, response(2, 1, true));
        assert.equal(fixture.since_summary(), 1,
          "a valid sequenced ack still advances global checkpoint history");
      }
      assert.equal(fixture.pending(), true, "old completion must not settle a new attempt");
      // The new proposal uses its own CSN and the next server sequence.
      const sequence = duringUpload ? 1 : 3;
      const raw = JSON.parse(proposal("local", sequence));
      raw.clientSequenceNumber = wire.messageBatches[0][0].clientSequenceNumber;
      receive(fixture, JSON.stringify(raw), response(sequence + 1, sequence, true));
      assert.equal(await next, "ok:published");
      fixture.advance(9000);
      assert.equal(fixture.pending(), false);
      fixture.close();
    }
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
