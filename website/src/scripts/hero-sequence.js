// The hero's pending contour gets sequenced while the hero is in view: its
// dashes close, it takes terrain brown and the next SN, settles into the
// field, and a new pending edit fades in upstream. The SN keeps counting, so
// the field reads as a live stream. Timers count only active time (hero in
// view, tab shown, not paused), so nothing jumps on resume. Reduced motion
// keeps the static pending line and no control.

const REST_MS = 3600; // pending, waiting for the sequencer
const HOLD_MS = 2600; // stamped with its SN
const SETTLE_MS = 900; // joined the terrain, before the next edit arrives
const SWAP_MS = 240; // label crossfade
const FIRST_SN = 1141; // the next stamp after the field's SN 1140

export function initHeroSequence() {
  const media = window.matchMedia("(prefers-reduced-motion: reduce)");
  const field = document.querySelector("[data-contour-field]");
  const line = field?.querySelector("[data-pending-line]");
  const label = field?.querySelector("[data-pending-label]");
  const textPath = label?.querySelector("textPath");
  const pause = document.querySelector("[data-field-pause]");
  if (!field || !line || !label || !textPath || !pause || media.matches) return;

  let visible = false;
  let stopped = false;

  pause.hidden = false;
  pause.addEventListener("click", () => {
    const paused = field.dataset.paused !== "true";
    field.dataset.paused = String(paused);
    pause.setAttribute("aria-pressed", String(paused));
    pause.textContent = paused ? "Resume motion" : "Pause motion";
  });

  new IntersectionObserver(([entry]) => {
    visible = entry.isIntersecting;
  }).observe(field);

  const active = () =>
    visible && !document.hidden && field.dataset.paused !== "true";

  // Resolves after `ms` of active time; never resolves once stopped.
  const wait = (ms) =>
    new Promise((resolve) => {
      let left = ms;
      const tick = setInterval(() => {
        if (stopped) return clearInterval(tick);
        if (active()) left -= 100;
        if (left <= 0) {
          clearInterval(tick);
          resolve();
        }
      }, 100);
    });

  // Hand opacity from the load-in keyframes to inline styles, so the CSS
  // opacity transitions below can drive it.
  const takeOver = (el) => {
    el.style.animation = "none";
    el.style.opacity = "1";
  };

  async function run() {
    let sn = FIRST_SN;
    await wait(REST_MS);
    takeOver(line);
    takeOver(label);
    while (!stopped) {
      // Sequenced: the dashes close, it takes terrain brown and the next SN.
      line.classList.add("stamped");
      label.style.opacity = "0";
      await wait(SWAP_MS);
      textPath.textContent = `SN ${sn++}`;
      label.classList.remove("pending");
      label.style.opacity = "1";
      await wait(HOLD_MS);

      // Settled: it joins the terrain and its label goes.
      line.classList.add("settled");
      label.style.opacity = "0";
      await wait(SETTLE_MS);

      // A new edit arrives upstream: pending again, faded in.
      line.style.transition = "none";
      line.style.opacity = "0";
      line.classList.remove("stamped", "settled");
      line.getBoundingClientRect(); // commit the reset before fading in
      line.style.transition = "";
      line.style.opacity = "1";
      textPath.textContent = "pending";
      label.classList.add("pending");
      label.style.opacity = "1";
      await wait(REST_MS);
    }
  }

  media.addEventListener("change", () => {
    if (!media.matches) return;
    stopped = true;
    line.classList.remove("stamped", "settled");
    line.removeAttribute("style");
    label.removeAttribute("style");
    textPath.textContent = "pending";
    label.classList.add("pending");
    pause.hidden = true;
    delete field.dataset.paused;
  });

  run();
}
