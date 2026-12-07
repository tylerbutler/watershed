import { NonEmpty } from "../gleam.mjs";

// Count real linked-list edge reads, including temporary accumulator lists.
export function listWork(work) {
  const previous = Object.getOwnPropertyDescriptor(NonEmpty.prototype, "tail");
  if (previous) throw new Error("list-work observer is already installed");
  const counter = { active: true, reads: 0 };
  Object.defineProperty(NonEmpty.prototype, "tail", {
    configurable: true,
    set(tail) {
      Object.defineProperty(this, "tail", {
        configurable: true,
        enumerable: true,
        get() {
          if (counter.active) counter.reads++;
          return tail;
        },
      });
    },
  });
  try {
    work();
    return counter.reads;
  } finally {
    counter.active = false;
    delete NonEmpty.prototype.tail;
  }
}
