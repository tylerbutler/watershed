import assert from "node:assert/strict";
import test from "node:test";
import { launchBrowserTest } from "./browser-test-harness.mjs";

const base = process.env.WATERSHED_WEBSITE_URL ?? "http://127.0.0.1:4321";

async function mobilePage(t) {
  const browser = await launchBrowserTest(t);
  const page = await browser.newPage();
  await page.setViewport({
    width: 390,
    height: 844,
    isMobile: true,
    hasTouch: true,
  });
  await page.emulateMediaFeatures([
    { name: "prefers-reduced-motion", value: "reduce" },
  ]);
  return page;
}

test("mobile guide keeps the race and both actual results in one viewport", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.goto(new URL("/guide/race/", base).href);
  await page.waitForSelector("[data-guide-race-add]:not([disabled])");

  async function checkProofFits() {
    const height = await page.evaluate(() => {
      const elements = [
        document.querySelector(".gr-controls"),
        ...document.querySelectorAll(".gr-client"),
      ];
      const rects = elements.map((element) => element.getBoundingClientRect());
      return Math.max(...rects.map((rect) => rect.bottom)) -
        Math.min(...rects.map((rect) => rect.top));
    });
    assert.ok(height <= 812, `action and both boards span ${height}px of an 844px viewport`);
    assert.equal(
      await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth),
      true,
    );
  }

  await checkProofFits();
  await page.click("[data-guide-race-add]");
  await page.waitForFunction(
    () => document.querySelector("[data-guide-race-status]").textContent.includes("Converged") &&
      document.querySelectorAll('.gr-client[data-client="b"] .gr-note').length === 3,
  );
  await checkProofFits();
  const boards = await page.$$eval(".gr-client", (clients) =>
    clients.map((client) =>
      [...client.querySelectorAll(".gr-note-text")].map((note) => note.textContent)
    )
  );
  assert.deepEqual(boards, [
    ["ship week went smoothly", "deploys got faster", "standup stayed short"],
    ["ship week went smoothly", "deploys got faster", "standup stayed short"],
  ]);
  await page.click("[data-guide-race-reset]");
  assert.deepEqual(
    await page.$$eval(".gr-client", (clients) =>
      clients.map((client) => client.querySelectorAll(".gr-note").length)
    ),
    [1, 1],
  );
});

test("mobile sheet index discloses all routes without consuming the first screen", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.goto(new URL("/guide/", base).href);
  assert.ok(
    await page.$eval(".sheet-index", (header) => header.getBoundingClientRect().height < innerHeight / 5),
    "closed mobile index must leave the first screen for page content",
  );
  const toggle = ".si-toggle";
  await page.focus(toggle);
  await page.keyboard.press("Enter");
  assert.equal(await page.$eval(toggle, (button) => button.getAttribute("aria-expanded")), "true");
  await page.keyboard.press("Escape");
  assert.equal(await page.$eval(toggle, (button) => button.getAttribute("aria-expanded")), "false");
  await page.keyboard.press("Enter");
  assert.equal(await page.$eval('.si-nav a[href="/structures"]', (link) => link.checkVisibility()), true);
  await page.focus('.si-nav a[href="/structures"]');
  await page.keyboard.press("Escape");
  assert.equal(await page.$eval(toggle, (button) => button === document.activeElement), true);
  assert.equal(await page.$eval(".si-nav", (nav) => nav.checkVisibility()), false);
  await page.keyboard.press("Enter");
  await page.click('.si-nav a[href="/structures"]');
  await page.waitForSelector(".si-toggle[aria-expanded=false]");
  assert.equal(await page.$eval(".si-nav", (nav) => nav.checkVisibility()), false);

  await page.setViewport({ width: 1440, height: 1000 });
  await page.waitForFunction(() => document.querySelector(".si-nav").checkVisibility());
  assert.equal(await page.$eval(toggle, (button) => button.checkVisibility()), false);
  await page.setJavaScriptEnabled(false);
  await page.goto(new URL("/guide/", base).href);
  assert.equal(await page.$eval('.si-nav a[href="/structures"]', (link) => link.checkVisibility()), true);
});

test("the mobile recorder does not intercept the disconnect experiment", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.goto(new URL("/", base).href);
  await page.waitForSelector("[data-strip-race]:not([disabled])");
  const cut = '.rig [data-client="b"] .link-btn';
  await page.$eval(cut, (button) => button.scrollIntoView({ block: "end", behavior: "instant" }));
  assert.equal(await page.$eval(cut, (button) => {
    const rect = button.getBoundingClientRect();
    return button.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
  }), true, "the recorder must not cover Cut link");
  await page.click(cut);
  assert.match(await page.$eval(cut, (button) => button.textContent), /Restore/);
  await page.click(cut);
  await page.click("[data-strip-race]");
  await page.waitForFunction(
    () => document.querySelector("[data-status]").textContent.includes("Converged"),
  );
  const values = await page.$$eval(".strip-client", (clients) =>
    clients.map((client) =>
      [...client.querySelectorAll(".strip-val")].map((value) => value.textContent)
    )
  );
  assert.ok(values.every((value) => JSON.stringify(value) === JSON.stringify(values[0])));
});

test("mobile counter races keep live totals and pending deltas beside the action", { timeout: 45_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.emulateMediaFeatures([
    { name: "prefers-reduced-motion", value: "no-preference" },
  ]);
  await page.goto(new URL("/structures/counters/", base).href);
  await page.waitForSelector("[data-race]:not([disabled])");
  for (const [mode, expected] of [["counter", "133"], ["gcounter", "28"], ["pn", "+47"]]) {
    const toggle = `#${mode} [data-structure-toggle]`;
    await page.focus(toggle);
    await page.keyboard.press("Enter");
    await page.waitForFunction(
      (mode) => document.querySelector(`[data-demo-rig]`).dataset.dds === mode &&
        document.querySelector(`#${mode} [data-structure-demo]`).getAnimations().length === 0,
      {},
      mode,
    );
    const recorder = await page.$("[data-gauge-strip]");
    assert.ok(recorder, "counter races need a compact action/evidence comparison");
    await page.waitForSelector("[data-gauge-strip]", { visible: true });
    await page.click("[data-strip-race]");
    await page.waitForFunction(
      () => [...document.querySelectorAll("[data-strip-delta]")].some((delta) => delta.textContent.includes("unsequenced")),
    );
    await page.waitForFunction(
      (expected) => [...document.querySelectorAll("[data-strip-total]")].every((value) => value.textContent === expected) &&
        [...document.querySelectorAll("[data-strip-delta]")].every((delta) => delta.textContent === ""),
      {},
      expected,
    );
    assert.ok(await page.$eval("[data-gauge-strip]", (strip) => {
      const rect = strip.getBoundingClientRect();
      return rect.top >= 0 && rect.bottom <= innerHeight;
    }), "all three totals must remain beside the race action");
    await page.focus(toggle);
    await page.keyboard.press("Enter");
    await page.waitForFunction(
      (mode) => document.querySelector(`#${mode} [data-structure-demo]`).hidden,
      {},
      mode,
    );
  }
});

test("the mobile field atlas presents a family choice before secondary reading routes", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.goto(new URL("/structures/", base).href);
  assert.ok(await page.$eval(".family h2", (heading) => {
    const rect = heading.getBoundingClientRect();
    return rect.top >= 0 && rect.bottom <= innerHeight;
  }), "the first family must be discoverable without scrolling through unrelated reading routes");
  await page.click('.family[href="/structures/counters"]');
  await page.waitForSelector("#counter [data-structure-toggle]");
  assert.equal(new URL(page.url()).pathname.replace(/\/$/, ""), "/structures/counters");
});

test("search has a readable prompt and a route onward after no results", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.goto(new URL("/search/", base).href);
  await page.waitForSelector(".pagefind-ui__search-input");
  const prompt = await page.$eval(".pagefind-ui__search-input", (input) => ({
    opacity: getComputedStyle(input, "::placeholder").opacity,
    labeled: [...input.labels].some((label) => label.checkVisibility()),
  }));
  assert.equal(prompt.opacity, "1", "Pagefind's faint placeholder must not override the sheet's readable text");
  assert.equal(prompt.labeled, true);
  await page.type(".pagefind-ui__search-input", "qzxvnonexistent");
  await page.waitForFunction(
    () => document.querySelector(".pagefind-ui__message")?.textContent.includes("No results"),
  );
  assert.equal(await page.$eval('.s-search-help a[href="/structures"]', (link) => link.checkVisibility()), true);
});

test("search can recover from a failed UI bundle without stranding the reader", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  let failBundle = true;
  await page.setRequestInterception(true);
  page.on("request", (request) => {
    if (failBundle && new URL(request.url()).pathname === "/pagefind/pagefind-ui.js") {
      void request.abort();
    } else {
      void request.continue();
    }
  });
  await page.goto(new URL("/search/", base).href);
  await page.waitForSelector('.s-note[role="status"] a');
  assert.equal(await page.$eval('.s-search-help a[href="/guide"]', (link) => link.checkVisibility()), true);
  assert.equal(await page.$eval('.s-search-help a[href="/structures"]', (link) => link.checkVisibility()), true);
  failBundle = false;
  await page.click('.s-note[role="status"] a');
  await page.waitForSelector(".pagefind-ui__search-input");
  await page.type(".pagefind-ui__search-input", "counter");
  await page.waitForSelector(".pagefind-ui__result-link");
});

test("the search shortcut opens focused search without intercepting text entry", { timeout: 30_000 }, async (t) => {
  const page = await mobilePage(t);
  await page.setViewport({ width: 1440, height: 1000 });
  await page.goto(new URL("/guide/", base).href);
  await page.keyboard.down("Control");
  await page.keyboard.press("k");
  await page.keyboard.up("Control");
  await page.waitForSelector(".pagefind-ui__search-input", { timeout: 10_000 });
  assert.equal(await page.$eval(".pagefind-ui__search-input", (input) => input === document.activeElement), true);
  await page.keyboard.type("k");
  assert.equal(await page.$eval(".pagefind-ui__search-input", (input) => input.value), "k");
  assert.equal(await page.$eval(".pagefind-ui__search-input", (input) => {
    const event = new KeyboardEvent("keydown", {
      key: "k", ctrlKey: true, bubbles: true, cancelable: true,
    });
    input.dispatchEvent(event);
    return event.defaultPrevented;
  }), false, "editing fields must retain their own modifier shortcuts");
  await page.goto(new URL("/guide/", base).href);
  await page.keyboard.down("Alt");
  await page.keyboard.press("k");
  await page.keyboard.up("Alt");
  assert.equal(new URL(page.url()).pathname.replace(/\/$/, ""), "/guide");
});
