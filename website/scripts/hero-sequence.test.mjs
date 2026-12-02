import test from "node:test";
import assert from "node:assert/strict";
import { openBrowserTest } from "./browser-test-harness.mjs";

const base = process.env.WATERSHED_WEBSITE_URL ?? "http://127.0.0.1:4321";

const state = (page) =>
  page.evaluate(() => {
    const line = document.querySelector("[data-pending-line]");
    const label = document.querySelector("[data-pending-label]");
    const pause = document.querySelector("[data-field-pause]");
    return {
      stamped: line.classList.contains("stamped"),
      label: label.textContent.trim(),
      pauseHidden: pause.hidden,
      pausePressed: pause.getAttribute("aria-pressed"),
    };
  });

test("the hero pending contour gets sequenced, and Pause freezes it", { timeout: 60_000 }, async (t) => {
  const { page, errors } = await openBrowserTest(t, {
    reducedMotion: false,
    captureConsoleErrors: false,
  });
  await page.goto(new URL("/", base).href);

  const start = await state(page);
  assert.equal(start.label, "pending");
  assert.equal(start.stamped, false);
  assert.equal(start.pauseHidden, false, "the pause control appears when motion runs");

  // The sequencer stamps the pending edit with the next SN after SN 1140.
  await page.waitForFunction(
    () => document.querySelector("[data-pending-line]").classList.contains("stamped"),
    { timeout: 15_000 },
  );
  await page.waitForFunction(
    () => document.querySelector("[data-pending-label]").textContent.trim() === "SN 1141",
    { timeout: 5_000 },
  );

  // Pause holds the field exactly where it is.
  await page.click("[data-field-pause]");
  const paused = await state(page);
  assert.equal(paused.pausePressed, "true");
  const pathBefore = await page.$eval("#contour-0", (el) => el.getAttribute("d"));
  await new Promise((resolve) => setTimeout(resolve, 9_000));
  const held = await state(page);
  assert.equal(held.label, paused.label, "the cycle waits while paused");
  assert.equal(held.stamped, paused.stamped);
  assert.equal(
    await page.$eval("#contour-0", (el) => el.getAttribute("d")),
    pathBefore,
    "the drift waits while paused",
  );

  await page.click("[data-field-pause]");
  assert.equal((await state(page)).pausePressed, "false");
  assert.deepEqual(errors, []);
});

test("reduced motion shows a static pending contour and no pause control", { timeout: 30_000 }, async (t) => {
  const { page, errors } = await openBrowserTest(t, {
    reducedMotion: true,
    captureConsoleErrors: false,
  });
  await page.goto(new URL("/", base).href);
  await new Promise((resolve) => setTimeout(resolve, 6_000));
  const still = await state(page);
  assert.equal(still.label, "pending");
  assert.equal(still.stamped, false);
  assert.equal(still.pauseHidden, true);
  assert.deepEqual(errors, []);
});
