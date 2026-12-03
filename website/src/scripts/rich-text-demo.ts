// Live RichTextOt convergence demo: three real Quill editors share one
// rich_text_ot (Quill-Delta-shaped OT) document, driven through the in-memory
// sluice (see ./demo/sluice-rig.ts for the shared orchestration) exactly like
// ../json-ot-demo.ts. rich_text_ot is the *other* single-op-in-flight OT kernel —
// same client-transform protocol as json_ot, but its algebra is quill-delta's
// retain/insert/delete + attribute patches + embeds, addressed by UTF-16 code
// unit, not a JSON path. This file only bridges watershed's public JS facade
// and the generated `rich_text_ot` codec to a real Quill instance through the
// approved ./demo/rich-text-adapter.js; it never reimplements OT or transform.
//
// Everything DDS-shaped goes through `watershed` — create/resolve, submit,
// view, subscribe, and the handle round-trip. `rich_text_ot` is imported for its
// delta/selection codec only, which is public API in the same sense
// `watershed/json_ot` is: the facade's own signatures are written in its types
// (`submit_rich_text_ot(delta: rich_text_ot.Delta)`).
//
// Each editor:
//   - submits only user-sourced Quill deltas, decoded through the generated
//     `rich_text_ot` codec (`parse_delta`) and routed through
//     `watershed.submit_rich_text_ot` via the shared rig's `submit` (so pending
//     markers, op log, and convergence status all come from the same place
//     every other rig demo uses);
//   - applies remote deltas incrementally via `watershed.subscribe_rich_text_ot`,
//     which narrows the channel's event stream to rich-text changes — no
//     polling of the full document after an edit, only on setup/reset;
//   - keeps Quill's native History (undo/redo) scoped to user edits only
//     (`history: { userOnly: true }`), so remote "api"-sourced updates never
//     land on the local undo stack but still shift it correctly;
//   - renders peer selections via quill-cursors, reconciled through the same
//     adapter used for real Quill instances everywhere else. Presence has no
//     ripple-capable path through the in-memory sluice (`sluice_js`/`sluice`
//     never route `send_ripple`/`subscribe_ripples`), so peer selections
//     travel over a small isolated in-page roster broadcaster instead — it
//     exercises the identical adapter reconciliation semantics the real
//     ripple transport would. That broadcaster is synchronous (same-page,
//     no simulated latency) and always races ahead of the rig's
//     latency-modelled op delivery, so a remote RichTextOtChanged's author
//     entry is already post-edit by the time it lands here; `applyChange`
//     is called with `authorSelectionAlreadyApplied: true` so the adapter
//     leaves that one cached entry alone instead of double-shifting it.
import { watershed } from "./demo/generated-runtime.ts";
import { richTextOt } from "./demo/generated-runtime.ts";
import { json } from "./demo/generated-runtime.ts";
import {
  createSluiceRig,
  type Delivery,
  type RigClient,
} from "./demo/sluice-rig.ts";
import {
  expectOk,
  isOk,
  resultError,
  resultValue,
  type ResultValue,
} from "./demo/generated-runtime.ts";
import { settleNetwork } from "./demo/sluice-runtime.ts";
import { withLegacyGeneratedDocument } from "./demo/legacy-generated-document.ts";
import {
  createRichTextOtAdapter,
  type RichTextOtAdapter,
  type PeerSelectionEntry,
  type RichTextOtSelection,
} from "./demo/rich-text-adapter.js";

import Quill from "quill";
import "quill/dist/quill.snow.css";
import QuillCursors from "quill-cursors";

Quill.register("modules/cursors", QuillCursors);

// ── Quill delta <-> generated rich_text_ot codec ───────────────────────────────
// The generated codec's `delta_from_json`/`delta_to_json` (de)serialize a
// *bare* array of ops (`[{...}, ...]`), matching every `test/fixtures/
// rich_text_ot/*.json` fixture's `base`/`deltas.*` shape — not Quill's
// own `{ops: [...]}` wrapper. Quill's own `Delta` constructor happens to
// accept a bare op array directly (`new Delta(opsArray)`), so the bare array
// is exactly what both `updateContents`/`setContents` and this codec want.
type QuillOp = Record<string, unknown>;
type GleamDelta = ResultValue<ReturnType<typeof richTextOt.parse_delta>>;
type RichTextOtDocument = ResultValue<
  ReturnType<typeof watershed.rich_text_ot_view>
>;
type RichTextOt = ResultValue<
  ReturnType<typeof watershed.create_rich_text_ot>
>;

/** Decode a Quill Delta's `.ops` (or a bare op array) through the generated
 * codec, or `null` on a decode `Error` (logged, never thrown/swallowed). */
function decodeDelta(ops: QuillOp[], context: string): GleamDelta | null {
  const parsed = richTextOt.parse_delta(JSON.stringify(ops));
  const value = resultValue(parsed);
  if (value !== null) return value;
  console.error(
    `watershed rich-text demo: could not decode ${context} as a rich_text_ot delta`,
    resultError(parsed),
  );
  return null;
}

function deltaToOps(delta: GleamDelta): QuillOp[] {
  return JSON.parse(json.to_string(richTextOt.delta_to_json(delta))) as QuillOp[];
}

function documentToOps(document: RichTextOtDocument): QuillOp[] {
  return JSON.parse(
    json.to_string(richTextOt.document_to_json(document)),
  ) as QuillOp[];
}

function isQuillOp(value: unknown): value is QuillOp {
  return typeof value === "object" && value !== null;
}

function opsOf(delta: unknown): QuillOp[] {
  if (Array.isArray(delta) && delta.every(isQuillOp)) return delta;
  if (typeof delta !== "object" || delta === null || !("ops" in delta)) {
    return [];
  }
  const ops = delta.ops;
  return Array.isArray(ops) && ops.every(isQuillOp) ? ops : [];
}

/**
 * The adapter's `TransformSelection` callback: reorders args to
 * `(selection, delta, isOwnOperation)`, calls the generated
 * `rich_text_ot.transform_selection(delta, selection, isOwnOperation)`, and
 * unwraps its `Result(Selection, Error)` — falling back to the
 * untransformed selection and logging on `Error` rather than ever passing
 * the `Result` wrapper through as a selection.
 */
function transformSelection(
  selection: RichTextOtSelection,
  delta: unknown,
  isOwnOperation: boolean,
): RichTextOtSelection {
  const gleamDelta = decodeDelta(opsOf(delta), "a peer-selection delta");
  if (gleamDelta == null) return selection;
  const length = Math.max(0, selection.length);
  const gleamSelection = resultValue(
    richTextOt.selection(Math.max(0, selection.index), length),
  );
  if (gleamSelection === null) return selection;
  const transformed = richTextOt.transform_selection(
    gleamDelta,
    gleamSelection,
    isOwnOperation,
  );
  if (isOk(transformed)) {
    const out = transformed[0];
    return {
      index: richTextOt.selection_index(out),
      length: richTextOt.selection_length(out),
    };
  } else {
    console.error(
      "watershed rich-text demo: transform_selection failed",
      resultError(transformed),
    );
    return selection;
  }
}

// ── Describing an op for the shared op log / pending marker label ──────────
function describeOps(ops: QuillOp[]): string {
  let cursor = 0;
  for (const op of ops) {
    if (typeof op.retain === "number") {
      const attrs = op.attributes as Record<string, unknown> | undefined;
      if (attrs) return `format ${Object.keys(attrs).join(",")} @${cursor}`;
      cursor += op.retain;
      continue;
    }
    if (typeof op.delete === "number") return `delete ${op.delete} @${cursor}`;
    if (op.insert !== undefined) {
      if (typeof op.insert === "string") {
        const preview =
          op.insert.length > 10 ? `${op.insert.slice(0, 10)}…` : op.insert;
        return `insert “${preview}” @${cursor}`;
      }
      const kind = Object.keys(op.insert as Record<string, unknown>)[0] ?? "embed";
      return `insert ${kind} @${cursor}`;
    }
  }
  return "no-op";
}

// ── Client identity / colors ────────────────────────────────────────────────
const CLIENT_IDS = ["a", "b", "c"];
const CLIENT_LABEL: Record<string, string> = {
  a: "Client A",
  b: "Client B",
  c: "Client C",
};
// A third, locally-scoped accent alongside the site's magenta/waterline pair —
// see the component stylesheet for `--client-a/b/c`.
const PEER_META: Record<string, { name: string; color: string }> = {
  a: { name: "Client A", color: "var(--client-a)" },
  b: { name: "Client B", color: "var(--client-b)" },
  c: { name: "Client C", color: "var(--client-c)" },
};

const DOC_KEY = "doc"; // root-map key holding the shared rich-text handle

const BASELINE_OPS: QuillOp[] = [
  { insert: "Watershed " },
  { insert: "keeps", attributes: { bold: true } },
  { insert: " every replica in the " },
  { insert: "same state", attributes: { color: "#9d174d" } },
  { insert: ".\n" },
];

const IMAGE_DATA_URI =
  "data:image/svg+xml;utf8," +
  encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="40">' +
      '<rect width="64" height="40" fill="#e8e3d8" stroke="#25203a"/>' +
      '<text x="32" y="24" font-size="11" text-anchor="middle" fill="#7a2455">stake</text>' +
      "</svg>",
  );

function h(client: RigClient): RichTextOt {
  return client.handle as RichTextOt;
}

interface ClientUI {
  quill: InstanceType<typeof Quill>;
  adapter: RichTextOtAdapter;
  cursors: QuillCursors;
  knownCursors: Set<string>;
}

function optimisticDocument(client: RigClient): RichTextOtDocument | null {
  return resultValue(watershed.rich_text_ot_view(h(client)));
}

// ── Peer-selection roster: an isolated in-page broadcaster ──────────────────
// The in-memory sluice never routes `send_ripple`/`subscribe_ripples` (its
// `sluice_js`/core have no signal path), so there is no generic ripple
// transport to reuse here. This stand-in exercises the exact same adapter
// (`replacePeerSelections`) every ripple-backed presence integration would
// call — it just delivers synchronously, in-page, instead of over a document
// channel.
function createRoster(clientIds: string[]) {
  const state: Record<string, RichTextOtSelection | null> = {};
  const adapters: Record<string, RichTextOtAdapter> = {};
  for (const id of clientIds) state[id] = null;

  function snapshotFor(excludeId: string): PeerSelectionEntry[] {
    return clientIds
      .filter((id) => id !== excludeId && state[id] != null)
      .map((id) => ({
        id,
        selection: state[id],
        name: PEER_META[id].name,
        color: PEER_META[id].color,
      }));
  }

  return {
    register(id: string, adapter: RichTextOtAdapter) {
      adapters[id] = adapter;
    },
    publish(id: string, selection: RichTextOtSelection | null) {
      state[id] = selection;
      for (const otherId of clientIds) {
        if (otherId === id) continue;
        adapters[otherId]?.replacePeerSelections(snapshotFor(otherId));
      }
    },
    resetAll() {
      for (const id of clientIds) state[id] = null;
      for (const id of clientIds) adapters[id]?.replacePeerSelections([]);
    },
  };
}

export function initRichTextDemo() {
  const roster = createRoster(CLIENT_IDS);
  let currentRemoteAuthor: RigClient | null = null;
  // Quill instances / adapters must survive `reset()`: the rig wipes each
  // `RigClient.data` back to `{}` on every `boot()` (it's scratch space other
  // demos re-seed fresh each time — see json-ot-demo.ts's `a.data = {...}`).
  // Rich text instead needs the *same* Quill editor and adapter kept across a
  // reset (only their backing runtime/address change), so this demo keeps its
  // own map rather than storing UI state in `client.data`.
  const clientUIs: Record<string, ClientUI> = {};
  let rig: ReturnType<typeof createSluiceRig> = null;

  function ui(client: RigClient): ClientUI {
    return clientUIs[client.id];
  }

  function initClientUI(client: RigClient) {
    const mount = client.el.querySelector("[data-quill-root]");
    if (!(mount instanceof HTMLElement)) {
      throw new Error(`rich-text demo: missing [data-quill-root] for ${client.id}`);
    }
    const quill = new Quill(mount, {
      theme: "snow",
      modules: {
        toolbar: [["bold", "italic", "underline"], ["image"]],
        cursors: { transformOnTextChange: false },
        history: { userOnly: true, delay: 400, maxStack: 100 },
      },
    });
    const cursors = quill.getModule("cursors") as QuillCursors;

    const adapter = createRichTextOtAdapter({
      editor:
        quill as Parameters<typeof createRichTextOtAdapter>[0]["editor"],
      submitChange: (delta) => {
        const ops = opsOf(delta);
        const gleamDelta = decodeDelta(ops, `${client.id}'s local edit`);
        if (gleamDelta == null) return;
        const rt = h(client);
        rig?.submit(
          client,
          "richtext",
          () => watershed.submit_rich_text_ot(rt, gleamDelta),
          describeOps(ops),
        );
      },
      onLocalSelection: (selection) => roster.publish(client.id, selection),
      onPeerSelections: (peers) => renderPeers(client, peers),
      transformSelection,
      initialPeers: [],
    });
    roster.register(client.id, adapter);

    clientUIs[client.id] = {
      quill,
      adapter,
      cursors,
      knownCursors: new Set<string>(),
    } satisfies ClientUI;
  }

  function renderPeers(client: RigClient, peers: ReadonlyArray<PeerSelectionEntry>) {
    const clientUi = ui(client);
    const seen = new Set<string>();
    for (const peer of peers) {
      const id = String(peer.id);
      seen.add(id);
      if (!clientUi.knownCursors.has(id)) {
        clientUi.cursors.createCursor(
          id,
          String(peer.name ?? id),
          String(peer.color ?? "#7a7a7a"),
        );
        clientUi.knownCursors.add(id);
      }
      if (peer.selection) {
        clientUi.cursors.moveCursor(id, peer.selection);
      } else {
        clientUi.cursors.removeCursor(id);
        clientUi.knownCursors.delete(id);
      }
    }
    for (const id of [...clientUi.knownCursors]) {
      if (!seen.has(id)) {
        clientUi.cursors.removeCursor(id);
        clientUi.knownCursors.delete(id);
      }
    }

    const list = client.el.querySelector("[data-peer-list]");
    if (list) {
      list.replaceChildren();
      for (const peer of peers) {
        const li = document.createElement("li");
        const swatch = document.createElement("span");
        swatch.className = "peer-swatch";
        swatch.style.background = String(peer.color ?? "#7a7a7a");
        const label = document.createElement("span");
        label.textContent = peer.selection
          ? `${peer.name} @${peer.selection.index}${
              peer.selection.length ? `–${peer.selection.index + peer.selection.length}` : ""
            }`
          : `${peer.name} (no selection)`;
        li.append(swatch, label);
        list.append(li);
      }
    }
  }

  function loadBaselineInto(client: RigClient) {
    const clientUi = ui(client);
    const doc = optimisticDocument(client);
    if (doc == null) return;
    clientUi.adapter.loadDocument(documentToOps(doc));
    clientUi.quill.history.clear();
    clientUi.knownCursors.clear();
    clientUi.cursors.clearCursors();
  }

  function seedInto(rt: RichTextOt) {
    const seed = decodeDelta(BASELINE_OPS, "the baseline seed");
    if (seed == null) return;
    watershed.submit_rich_text_ot(rt, seed);
  }

  function render(client: RigClient) {
    const badge = client.el.querySelector("[data-pending-count]");
    if (badge instanceof HTMLElement) {
      const count = client.pending.length;
      badge.textContent = count > 0 ? "in flight / buffered" : "synced";
      badge.classList.toggle("is-pending", count > 0);
    }
    const canonicalEl = client.el.querySelector("[data-canonical]");
    if (canonicalEl) {
      const doc = optimisticDocument(client);
      canonicalEl.textContent = doc == null ? "" : canonicalOf(client, doc);
    }
  }

  function canonicalOf(_client: RigClient, doc: RichTextOtDocument): string {
    const text = documentToOps(doc)
      .map((op) => (typeof op.insert === "string" ? op.insert : op.insert !== undefined ? "▣" : ""))
      .join("")
      .replace(/\n+$/, "");
    return `“${text}”`;
  }

  rig = createSluiceRig({
    rig: "[data-rt-rig]",
    status: "[data-rt-status]",
    section: "#rt-demo",
    control: "rt",
    document: "rich-text-demo",
    clientIds: CLIENT_IDS,
    clientLabel: CLIENT_LABEL,
    onBeforeDeliver: (_delivery: Delivery, author) => {
      currentRemoteAuthor = author;
    },
    setup: (clients, server) => {
      for (const id of CLIENT_IDS) {
        if (!clientUIs[id]) initClientUI(clients[id]);
      }

      const a = clients["a"];
      const rtA = expectOk(
        withLegacyGeneratedDocument(a.doc, watershed.create_rich_text_ot),
        "RichTextOt channel creation failed",
      );
      seedInto(rtA);
      watershed.set(
        withLegacyGeneratedDocument(a.doc, watershed.root),
        DOC_KEY,
        watershed.rich_text_ot_handle_of(rtA),
      );
      a.handle = rtA;
      settleNetwork(server);

      for (const id of CLIENT_IDS) {
        const client = clients[id];
        let rt: RichTextOt;
        if (id === "a") {
          rt = rtA;
        } else {
          const stored = expectOk(
            watershed.get(
              withLegacyGeneratedDocument(client.doc, watershed.root),
              DOC_KEY,
            ),
            "RichTextOt handle lookup failed",
          );
          rt = expectOk(
            withLegacyGeneratedDocument(
              client.doc,
              watershed.resolve_rich_text_ot,
              stored,
            ),
            "RichTextOt channel resolve failed",
          );
          client.handle = rt;
        }
        // The facade narrows the channel's event stream for us, so there is no
        // `instanceof` tag to test and no wrapper to unpack.
        watershed.subscribe_rich_text_ot(rt, (changed) => {
          const ops = deltaToOps(changed.delta);
          ui(client).adapter.applyChange({
            delta: ops,
            local: changed.local,
            author: changed.local ? undefined : (currentRemoteAuthor?.id ?? undefined),
            // This demo's roster (see createRoster above) broadcasts a
            // client's own selection synchronously the instant Quill
            // recomputes it — including right after that client's own
            // local edit — while the corresponding op still travels the
            // rig's simulated network latency. So by the time that op
            // lands here as a remote RichTextOtChanged, every peer's cache
            // already holds the author's *post-edit* selection, not their
            // pre-edit one. Transforming it again through this same delta
            // (the adapter's default contract) would double-shift it; tell
            // the adapter to leave the author's cached entry untouched
            // while still transforming every other cached peer as usual.
            authorSelectionAlreadyApplied: true,
          });
        });
        loadBaselineInto(client);
      }
      roster.resetAll();
    },
    render,
    canonical: (client) => {
      const doc = optimisticDocument(client);
      return doc == null ? "" : json.to_string(richTextOt.document_to_json(doc));
    },
  });
  if (!rig) return;

  // ── Scenarios ──────────────────────────────────────────────────────────
  function quillOf(id: string) {
    return clientUIs[id].quill;
  }

  function scenarioReset() {
    rig?.reset();
  }

  function scenarioSimultaneousTyping() {
    const a = quillOf("a");
    const b = quillOf("b");
    const at = Math.max(0, Math.floor(Math.min(a.getLength(), b.getLength()) / 2));
    a.insertText(at, "⟨A⟩", "user");
    b.insertText(at, "⟨B⟩", "user");
  }

  function scenarioConcurrentFormat() {
    const a = quillOf("a");
    const c = quillOf("c");
    const len = a.getLength();
    const start = Math.max(0, Math.floor(len / 3));
    const span = Math.max(1, Math.min(6, len - start - 1));
    a.formatText(start, span, "bold", true, "user");
    c.formatText(start, span, "color", "#1d4ed8", "user");
  }

  function scenarioDeletionRace() {
    const a = quillOf("a");
    const b = quillOf("b");
    const len = b.getLength();
    const start = Math.max(0, Math.floor(len / 4));
    const delSpan = Math.max(1, Math.min(4, len - start - 1));
    const fmtSpan = Math.max(1, Math.min(delSpan + 2, len - start - 1));
    b.deleteText(start, delSpan, "user");
    a.formatText(start, fmtSpan, "italic", true, "user");
  }

  function scenarioInsertEmbed() {
    const c = quillOf("c");
    const at = Math.max(0, c.getLength() - 1);
    c.insertEmbed(at, "image", IMAGE_DATA_URI, "user");
  }

  document.querySelector("[data-rt-reset]")?.addEventListener("click", scenarioReset);
  document
    .querySelector("[data-rt-race-type]")
    ?.addEventListener("click", scenarioSimultaneousTyping);
  document
    .querySelector("[data-rt-race-format]")
    ?.addEventListener("click", scenarioConcurrentFormat);
  document
    .querySelector("[data-rt-race-delete]")
    ?.addEventListener("click", scenarioDeletionRace);
  document
    .querySelector("[data-rt-embed]")
    ?.addEventListener("click", scenarioInsertEmbed);
  document.querySelector("[data-rt-step]")?.addEventListener("click", () => rig?.step());
  document
    .querySelector("[data-rt-settle]")
    ?.addEventListener("click", () => rig?.settleNow());
}
