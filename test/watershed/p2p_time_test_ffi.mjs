export function withClock(work) {
  const previousNow = Date.now;
  const previousSet = globalThis.setTimeout;
  const previousClear = globalThis.clearTimeout;
  let now = 0;
  let next = 0;
  const timers = new Map();
  Date.now = () => now;
  globalThis.setTimeout = (action, delay) => {
    timers.set(++next, { action, due: now + delay });
    return next;
  };
  globalThis.clearTimeout = (id) => timers.delete(id);
  try {
    return work((ms) => {
      now += ms;
      const due = [...timers].filter(([, timer]) => timer.due <= now);
      for (const [id, timer] of due) {
        if (!timers.delete(id)) continue;
        timer.action();
      }
    });
  } finally {
    Date.now = previousNow;
    globalThis.setTimeout = previousSet;
    globalThis.clearTimeout = previousClear;
  }
}
