import assert from "node:assert/strict";
import test from "node:test";
import { openBrowserTest } from "./browser-test-harness.mjs";

const base = process.env.WATERSHED_WEBSITE_URL ?? "http://127.0.0.1:4321";

test("guide race styles reach dynamically created notes", { timeout: 30_000 }, async (t) => {
  const { page, errors } = await openBrowserTest(t, { reducedMotion: false });
  await page.setRequestInterception(true);
  page.on("request", (request) => {
    if (new URL(request.url()).hostname === "tinylytics.app") {
      void request.respond({ status: 204, body: "" });
    } else {
      void request.continue();
    }
  });
  page.setDefaultTimeout(15_000);

  const response = await page.goto(new URL("/guide/race/", base).href, {
    waitUntil: "networkidle0",
  });
  assert.equal(response?.status(), 200);
  await page.$eval("[data-guide-race-add]", (el) => el.scrollIntoView());
  await page.waitForSelector("[data-guide-race-add]:not([disabled])");

  const sequencedStyle = await page.$eval(
    '[data-client="a"] .gr-note.is-sequenced',
    (el) => {
      const style = getComputedStyle(el);
      return {
        border: style.borderStyle,
        background: style.backgroundColor,
        color: style.color,
      };
    },
  );
  assert.equal(
    sequencedStyle.border,
    "solid",
    `sequenced note has no border (got border-style: ${sequencedStyle.border}); .gr-note is not reaching JS-created nodes`,
  );

  await page.$eval("[data-guide-race-pace]", (el) => {
    el.value = "0.25";
    el.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await page.evaluate(() => {
    Math.random = () => 1;
  });
  await page.$eval("[data-guide-race-latency-variance]", (el) => {
    el.checked = true;
    el.dispatchEvent(new Event("change", { bubbles: true }));
  });
  assert.equal(
    await page.$eval("[data-guide-race-latency-variance]", (el) => el.checked),
    true,
    "latency variance must be enabled before sampling jitter",
  );
  const inputEvents = await page.evaluateHandle(() => {
    const events = [];
    for (const type of ["pointerdown", "pointerup", "click"]) {
      document.addEventListener(type, (event) => {
        events.push({
          type,
          at: performance.now(),
          x: event.clientX,
          y: event.clientY,
          target: event.target instanceof Element
            ? event.target.outerHTML.slice(0, 400)
            : null,
          reducedMotion: matchMedia("(prefers-reduced-motion: reduce)").matches,
        });
      }, { capture: true, once: true });
    }
    return events;
  });
  await page.click("[data-guide-race-add]");
  try {
    await page.waitForSelector("[data-flow-layer] .flow-dot-label");
  } catch (error) {
    t.diagnostic(`Guide browser errors: ${JSON.stringify(errors)}`);
    try {
      const state = await page.evaluate((inputs) => {
        const button = document.querySelector("[data-guide-race-add]");
        return {
          browser: navigator.userAgent,
          reducedMotion: matchMedia("(prefers-reduced-motion: reduce)").matches,
          inputs,
          button: {
            disabled: button?.disabled,
            box: button?.getBoundingClientRect().toJSON(),
          },
          pace: document.querySelector("[data-guide-race-pace]")?.value,
          variance: document.querySelector("[data-guide-race-latency-variance]")?.checked,
          status: document.querySelector("[data-guide-race-status]")?.textContent,
          notes: [...document.querySelectorAll(".gr-note")]
            .map((note) => ({ class: note.className, text: note.textContent })),
          labels: [...document.querySelectorAll("[data-flow-layer] .flow-dot-label")]
            .map((label) => label.textContent),
        };
      }, inputEvents);
      t.diagnostic(`Guide race failure state: ${JSON.stringify(state)}`);
    } catch (diagnosticError) {
      t.diagnostic(`Guide race snapshot failed: ${diagnosticError.stack ?? diagnosticError}`);
    }
    throw error;
  }
  const flowLabel = await page.$eval(
    "[data-flow-layer] .flow-dot-label",
    (el) => el.textContent,
  );
  assert.match(
    flowLabel ?? "",
    /\b1100 ms\b/,
    "request marker does not show the expected 1000 + 100 ms jitter sample",
  );

  await page.waitForSelector('[data-client="a"] .gr-note.is-note-pending');
  const pendingStyle = await page.$eval(
    '[data-client="a"] .gr-note.is-note-pending',
    (el) => {
      const style = getComputedStyle(el);
      return {
        border: style.borderStyle,
        background: style.backgroundColor,
        color: style.color,
      };
    },
  );
  assert.equal(
    pendingStyle.border,
    "solid",
    `pending note has no border (got border-style: ${pendingStyle.border})`,
  );
  assert.notEqual(
    pendingStyle.background,
    sequencedStyle.background,
    `pending note background (${pendingStyle.background}) does not differ from sequenced note background (${sequencedStyle.background}); .gr-note.is-note-pending is not matching`,
  );
  assert.notEqual(
    pendingStyle.color,
    sequencedStyle.color,
    `pending note color (${pendingStyle.color}) does not differ from sequenced note color (${sequencedStyle.color}); .gr-note.is-note-pending is not matching`,
  );

  await page.waitForFunction(
    () => document.querySelector("[data-guide-race-status]")?.textContent?.includes("Converged"),
    { timeout: 15_000 },
  );
  assert.deepEqual(errors, []);
});
