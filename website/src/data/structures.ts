// ──────────────────────────────────────────────────────────────────────────
// watershed — data-structure catalog
// Single source of truth for the homepage field sheets and the /structures/*
// zoom-in pages. `rule`, `optimistic`, and `summary` reuse the homepage copy
// verbatim so the two surfaces never drift.
// ──────────────────────────────────────────────────────────────────────────

/** Merge model, matching the labels on the live demo picker. */
export type Kind = "DDS" | "CRDT" | "OT";

export interface Structure {
  /** Slug + anchor id; matches the demo picker `value` where one exists. */
  id: string;
  name: string;
  /** Gleam module path. */
  module: string;
  kind: Kind;
  /** Whether this structure appears in the homepage field-sheet stack. */
  onHomepage: boolean;
  /** One-line tagline for the detail-page header. */
  tagline: string;
  /** Merge / conflict rule (verbatim homepage copy). */
  rule: string;
  /** Optimistic behavior (verbatim homepage copy). */
  optimistic: string;
  /** Summary shape (verbatim homepage copy). */
  summary: string;
  /** How it works — one or more paragraphs, detail pages only. */
  how: string[];
  /** Best-fit use cases, detail pages only. */
  useCases: string[];
  /**
   * Dedicated demo page, for structures whose interaction doesn't fit the
   * shared gauge demo (e.g. SharedDirectory's tree). When set, the structure is
   * excluded from the family's shared live demo and its plate links here
   * instead.
   */
  demoHref?: string;
}

export interface Category {
  slug: string;
  name: string;
  /** Short header line for the category page and homepage group. */
  tagline: string;
  /** Lede paragraph(s) for the category page hero. */
  lede: string[];
  structures: Structure[];
}

const counters: Structure[] = [
  {
    id: "counter",
    name: "SharedCounter",
    module: "counter_kernel",
    kind: "DDS",
    onHomepage: true,
    tagline: "One number that many people can add to at once, without conflicts.",
    rule: "everyone sends +/− changes instead of overwriting, so simultaneous edits just add up",
    optimistic: "your change shows next to the confirmed total right away",
    summary: "only one number needs saving, since every change is an add",
    how: [
      "A shared counter holds a single integer. Each client submits a signed delta (+5, −1) rather than a new absolute value. Addition commutes, so the server can sequence deltas in any order and every replica lands on the same total.",
      "Shipping the change instead of the result is the whole trick: two clients incrementing at the same instant never clobber one another. A local delta renders immediately as an unsequenced Δ beside the committed value. When the sequencer stamps it, the pending delta folds into the total.",
    ],
    useCases: [
      "Live tallies: votes, reactions, attendees, items in a shared cart",
      "Running totals where concurrent +/− must never be lost and order does not matter",
      "Inventory or quota counters that many clients adjust at once",
    ],
  },
  {
    id: "gcounter",
    name: "GCounter",
    module: "g_counter_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "A count-up-only counter that stays correct even if an update arrives twice.",
    rule: "each client keeps its own tally; the totals combine safely even if a change arrives twice",
    optimistic:
      "your increment overlays the total in magenta until it's confirmed",
    summary: "each client's running tally reloads intact",
    how: [
      "A grow-only counter keeps one monotone count per replica. Client A only ever raises A's slot; client B only B's. The visible value is the sum of every slot.",
      "Merging two states takes the larger count for each replica. That pairwise maximum is idempotent, so a delta delivered twice (after a reconnect, say) changes nothing the second time. The price: a G-counter can only increase. It has no decrement.",
    ],
    useCases: [
      "Idempotent counters over at-least-once or unreliable delivery",
      "Distributed metrics where the same increment may arrive more than once",
      "The building block beneath the PN counter and other lattice counters",
    ],
  },
  {
    id: "pn",
    name: "PnCounter",
    module: "pn_counter_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "A counter that goes up and down and survives duplicate or out-of-order updates.",
    rule: "keeps separate up and down tallies, so it can move both ways and still shrug off duplicates",
    optimistic: "adds and subtractions can be re-sent without being counted twice",
    summary: "per-client tallies survive reconnect and repeated delivery",
    how: [
      "A single G-counter can only grow, which rules out decrements. A PN counter restores them by pairing two G-counters: a positive ledger and a negative ledger, each keyed by replica. The value you read is the positive sum minus the negative sum.",
      "Each half is a max-merge CRDT, so the whole thing is order- and duplicate-independent. A decrement re-delivered after reconnect is absorbed idempotently. The demo frames this as a cut-and-fill earthwork balance and lets you re-send a sequenced delta to watch the merge shrug it off. An op-based counter needs the runtime's sequence-number dedup to survive that; here the merge alone is enough.",
    ],
    useCases: [
      "Counters that go up and down under unreliable delivery (reserve/release, like/unlike)",
      "Collaborative budgets or capacity that both grows and shrinks concurrently",
      "Offline-first counters that reconcile on reconnect without dropping edits",
    ],
  },
];

const sets: Structure[] = [
  {
    id: "gset",
    name: "GSet",
    module: "g_set_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "A set you can only add to (the simplest one that always agrees).",
    rule: "an add-only set; once something is in, it stays, and merging is a plain union",
    optimistic:
      "your addition shows in magenta until it's confirmed",
    summary: "the confirmed set reloads as a permanent record",
    how: [
      "The simplest set CRDT. Elements can be added but never removed. Merging two replicas is a plain union (commutative, associative, and idempotent), so adds arrive in any order, any number of times, and everyone converges on the same membership.",
      "Removal is not expressible, which is what makes a G-set trivially correct. When you need removal, you layer tombstones on top: the 2P-set and OR-set below.",
    ],
    useCases: [
      "Append-only registries: recorded events, observed device IDs, seen keys",
      "Deduplicated event logs where membership only ever grows",
      "The base layer for removable set CRDTs",
    ],
  },
  {
    id: "twopset",
    name: "TwoPSet",
    module: "two_p_set_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "A set you can remove from, but a removed item never comes back.",
    rule: "supports removal, but once an item is removed it can never be added again",
    optimistic:
      "adds and removals show in magenta until they're confirmed",
    summary: "current items and removed ones reload together",
    how: [
      "A two-phase set layers a grow-only set of tombstones over a grow-only set of adds. An element is a member when it is in the add-set and absent from the tombstone-set.",
      "Both halves only grow, so merge is two unions and convergence is guaranteed. The trade-off is stark: once removed, an element can never be re-added, because the tombstone always wins. Concurrent add-versus-remove resolves remove-wins on every replica. A reset needs a fresh set rather than a shrinking op.",
    ],
    useCases: [
      "Membership where retirement is final: revoked credentials, decommissioned assets",
      "Audit or compliance sets where a removal must never silently reverse",
      "Cases where remove-wins is correct and re-adding is genuinely disallowed",
    ],
  },
  {
    id: "orset",
    name: "OrSet",
    module: "or_set_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "Add it, remove it, add it again: unlike a 2P-set, this one can bring an item back.",
    rule: "add, remove, and add again all work; if an add and a remove race, the add wins",
    optimistic:
      "your change overlays the list in magenta until it's confirmed",
    summary: "current members and their removal history reload intact",
    how: [
      "An observed-remove set gets around the 2P-set's one-way removal: you can add, remove, and add again. Every add attaches a unique causal tag (a dot), and a remove only tombstones the tags it has actually observed.",
      "If one client removes an element while another concurrently adds it under a fresh tag, the new tag survives and the element stays (add-wins). That bookkeeping lets an item be removed and later re-added without giving up add-wins concurrency.",
    ],
    useCases: [
      "Collaborative selections, tags, labels, and shopping carts",
      "Durable roster membership edited concurrently by many clients; transient online presence belongs in ripples",
      "Any removable set where re-adding a just-removed item must work",
    ],
  },
];

const maps: Structure[] = [
  {
    id: "map",
    name: "SharedMap",
    module: "map_kernel",
    kind: "DDS",
    onHomepage: true,
    tagline: "A shared key/value map where the most recent write to a key wins.",
    rule: "for each key, the most recent write wins, decided by server order",
    optimistic:
      "your writes show instantly, then lock in once the server confirms them",
    summary: "confirmed entries reload with their keys and insertion order intact",
    how: [
      "Watershed's flagship DDS follows the design of Fluid Framework's SharedMap. Keys map to JSON values, including supported encoded handles. Each set is sequenced, and for a given key the write with the highest sequence number wins. Its inner set, delete, and clear payloads match the @fluidframework/map operation encoding.",
      "Concurrent writes resolve deterministically by server order rather than by a merge function. A local write renders immediately; the ack promotes it, and if a higher-SN write to the same key arrives it replaces the value. Reference-generated corpus tests cover map state, events, and convergence. Attach and summary formats remain Watershed's own, so this does not imply drop-in Fluid container interoperability.",
      "Choose SharedMap for server-ordered JSON or handle state. Its summary keeps confirmed entries in insertion order, with no CRDT tombstones. LWWMap instead keeps strings, per-key timestamps, and tombstones, and reads keys in sorted order. Both can overwrite a concurrent losing value; neither preserves the disagreement for you.",
    ],
    useCases: [
      "Shared application state and settings objects edited by many clients",
      "The root of every sequenced document, where typed fields and channel handles live",
      "Key-value collaboration where a clear last-writer-wins rule is acceptable",
    ],
  },
  {
    id: "lww-map",
    name: "LWWMap",
    module: "lww_map_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "Shared string settings where a newer timestamp can beat a later server write.",
    rule: "the greater per-key timestamp wins; at equal time, a tombstone beats a value and writer ID breaks a set/set tie",
    optimistic: "your set or remove appears in magenta while confirmed entries stay in ink",
    summary: "values, timestamps, and retained tombstones reload together; visible entries read in sorted-key order",
    how: [
      "Try racing two gate settings. A writes open with a newer timestamp, then B's closed gets the later server sequence number. LWWMap keeps open. SharedMap would keep closed: it follows server order, while LWWMap follows each key's timestamp whether it runs on the sequenced runtime or on the JavaScript peer-to-peer mesh and relay.",
      "At equal time, the greater writer ID wins: B's closed beats A's open even though the values point the other way alphabetically. A tombstone still beats a value at the same time. That's different from OR-map's observed-remove, add-wins rule. Removal isn't unconditional remove-wins: an older write can't resurrect a tombstone, but a newer write can restore the key.",
      "The runtime supplies wall-clock time; the kernel advances it beyond the timestamp already observed or issued for that key, including pending edits and tombstones. Clock skew can still favor the writer whose clock is ahead. Last doesn't promise the most recent human action.",
      "You get string keys and string values, with set and remove. An empty string is a value. Unlike SharedMap's JSON values and supported encoded handles, LWWMap has no nested JSON or handle traversal, no clear, and no tombstone-pruning API. SharedMap reloads insertion order; LWWMap retains timestamped removals and returns visible entries sorted by key.",
      "Choose it when offline shared string settings need one deterministic winner and you can afford to lose another concurrent value. SharedMap drops a losing concurrent value too. Neither is an MV register or a field-wise merge; use MvRegister when someone needs to read and resolve the disagreement.",
    ],
    useCases: [
      "Offline shared string settings with an acceptable deterministic single winner",
      "Per-key labels and modes that reconcile across the JavaScript mesh or relay",
      "String state where timestamps, rather than server sequence, should choose the winner",
    ],
  },
  {
    id: "ormap",
    name: "OrMap",
    module: "or_map_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "A map where editing a key and deleting it at once won't lose the edit.",
    rule: "delete a key while someone else edits it, and the edit survives (the write wins)",
    optimistic: "edits and removals show locally at once, with confirmed set members alongside",
    summary: "entries remember their edit history, not just the current value",
    how: [
      "An OR-map applies the OR-set's observed-remove semantics to keyed entries. Each entry records causal dots; removing a key only tombstones the dots it has observed, so a concurrent write to the same key survives a delete (add-wins).",
      "Values can themselves be additive tallies, which turns the map into a keyed CRDT ledger. In the demo it appears as a stockpile ledger where striking a row hides it and re-opening submits a +0 delta to surface the retained tally.",
      "Switch the demo to string sets and each document gets a checklist. A adds draft while B adds reviewed: both members survive. Put those edits in SharedMap as separate JSON arrays instead and, in the same server order, only B's later whole array remains. A channel has one fixed, homogeneous mode: tallies, LWW registers, MV registers, or sets of strings. Switching between tallies and sets starts fresh OR-map replicas.",
      "In set mode, removing a member clears its observed add tags; removing a key also clears its observed members. An unseen concurrent addition survives. Removing the last member keeps a present empty set, while removing an absent member creates nothing. Add a removed key again and only its new members appear, even after an old delta is replayed. Causal metadata stays behind to enforce those removals; this is different from the tally mode's retained ledger.",
      "The demo runs the MV-register view as a separate instance of this structure from the ledger and string-set views, so switching to MV registers keeps the ledger or checklist you've been editing.",
      "In MV-register mode, race two revisions under gate-mode and you'll see both answers. The OR-map keeps the key alive through remove/write concurrency; the MV register keeps alternatives inside that key. Resolve observed combines the selected client's alternatives in an ordinary write. It replaces only those observed revisions, so an unseen offline writer can still bring another answer.",
    ],
    useCases: [
      "Keyed ledgers edited offline or concurrently (stockpiles, inventories, per-key counters)",
      "Per-document string labels and checklists where concurrent member edits must merge",
      "Maps where deleting and concurrently updating a key must not lose the update",
      "A CRDT-correct alternative to SharedMap when last-write-wins would drop data",
    ],
  },
  {
    id: "directory",
    name: "SharedDirectory",
    module: "directory_kernel",
    kind: "DDS",
    onHomepage: false,
    demoHref: "/directory",
    tagline: "SharedMap with folders: nested groups of keys, each keeping its own identity.",
    rule: "like SharedMap, but with folders; each folder keeps its identity even if it's deleted and remade",
    optimistic: "folder and key edits show immediately until the server confirms them",
    summary: "the whole folder tree reloads intact",
    how: [
      "SharedDirectory is SharedMap made recursive, modeled after Fluid Framework's SharedDirectory design. Every folder node has its own last-write-wins key/value store plus a named set of child folders, addressed by absolute path (/surveys, /surveys/intake). Storage resolves exactly like SharedMap: each set is sequenced, highest sequence number wins per key.",
      "The hard part is hierarchical identity, not storage. A folder can be created by two clients at the same instant, deleted, and recreated under the same path, and every replica must still agree on which folder is which. The kernel models that identity explicitly from creator ids, create-sequence data, and each op's reference sequence number. A stale op targeting an old instance of a path is ignored; concurrent same-name creates merge into a single folder. A flat map cannot express that.",
    ],
    useCases: [
      "Nested, collaboratively-edited state: document trees, project/site hierarchies, scene graphs",
      "Folder trees where two people may create, delete, or recreate the same path at once",
      "Anywhere a flat map's keys want structure (folders of readings, grouped settings)",
    ],
  },
];

const registers: Structure[] = [
  {
    id: "lww-register",
    name: "LWWRegister",
    module: "lww_register_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "One shared string where the newest timestamp wins—and the author breaks a tie.",
    rule: "the highest timestamp wins; equal timestamps break by replica ID, not arrival order",
    optimistic: "your revision appears immediately while its timestamp waits to merge",
    summary: "the winning value, timestamp, and author reload together",
    how: [
      "A last-writer-wins register stores one string plus the timestamp and replica ID that wrote it. Every replica merges by choosing the greater timestamp; if two writers use the same timestamp, the greater replica ID breaks the tie.",
      "That makes delivery order irrelevant, but it also makes the clock part of the data. The demo races two equal-time revisions, then re-delivers the winning delta: every client keeps the same winner and the duplicate changes nothing.",
    ],
    useCases: [
      "Offline settings where one deterministic winner is preferable to preserving every conflict",
      "Small shared labels, modes, or status fields with trustworthy clocks",
      "Cases where arrival order must not decide the winner",
    ],
  },
  {
    id: "mv-register",
    name: "MvRegister",
    module: "mv_register_kernel",
    kind: "CRDT",
    onHomepage: true,
    tagline: "One cell, several answers: concurrent revisions stay until someone resolves them.",
    rule: "keep concurrent writes; a new write replaces only the history its author has seen",
    optimistic: "your revision appears in magenta while the confirmed alternatives stay in ink",
    summary: "tagged alternatives and the full causal clock survive reload, including retired history",
    how: [
      "Last-write-wins picks a winner. A multi-value register keeps the disagreement: two offline authors can write different revisions and every replica converges on both. The returned list is sorted for display, not ranked by time or preference.",
      "Resolution is an ordinary write after reading the alternatives. It replaces those observed revisions, not an unseen third writer. Equal text from concurrent authors still occupies two entries; an empty string is a value, not deletion.",
    ],
    useCases: [
      "Offline settings where silently dropping a revision would be a mistake",
      "Review workflows that ask a person to combine concurrent answers",
      "One shared string with an explicit conflict-resolution step",
    ],
  },
  {
    id: "registers",
    name: "RegisterCollection",
    module: "register_collection_kernel",
    kind: "DDS",
    onHomepage: true,
    tagline: "Single-value cells you can read as first-writer-wins or most-recent-wins.",
    rule: "read the first uncontested write, or the most recent one (your choice, per read)",
    optimistic:
      "writes stay hidden until confirmed, then settle as the winner or a kept version",
    summary: "every competing version is kept, so either read rule still works later",
    how: [
      "A register holds a single value with two read strategies. An atomic read resolves the first non-concurrent writer (a consensus-flavored pick). A last-write-wins read returns the most recent version by sequence number.",
      "Concurrent versions are retained with their sequence numbers, so either policy can be applied at read time. Writes stay invisible until sequenced, then resolve as atomic winners or as retained versions.",
    ],
    useCases: [
      "Single-value cells that need a choice of conflict policy per read",
      "Config or setpoint values where you sometimes want first-writer, sometimes latest",
      "A coordination building block where retained versions matter",
    ],
  },
];

const sequences: Structure[] = [
  {
    id: "sequence",
    name: "SharedSequence",
    module: "sequence_kernel",
    kind: "CRDT",
    onHomepage: true,
    demoHref: "/sequence",
    tagline:
      "An ordered list many people can edit at once: insert, move, and reorder without losing anyone's changes.",
    rule: "each item keeps a stable identity, so concurrent inserts, moves, and deletes merge instead of fighting over index numbers",
    optimistic:
      "your edit shows immediately in magenta; items slide when the sequenced order lands",
    summary: "the sequenced list reloads intact; pending edits replay on top",
    how: [
      "A shared sequence holds an ordered list of JSON values. You address an edit by index (insert at 2, move 4 to 1), but the index only records intent. Underneath, every item has a stable identity, and the CRDT delta that ships is expressed against identities, not positions. Two replicas can therefore edit the same region concurrently and still converge: a move follows the item it named rather than whatever later occupies its slot, and two inserts at one position both survive in a deterministic order.",
      "The lattice merge is duplicate- and order-tolerant: a delta delivered twice, or after its neighbors, is absorbed without disturbing the list. Local edits apply optimistically and ride the sequenced stream as deltas; if the server rejects one, it rolls back and the remaining pending edits replay over the sequenced base.",
      "Replace is composed rather than native: it deletes the visible item and inserts the replacement at the same position as one collaborative operation (one pending entry, one wire op, one event). The identity-CRDT design and wire format are Watershed's own.",
    ],
    useCases: [
      "Shared itineraries, checklists, and ordered plans edited by many hands",
      "Reorderable collections (playlists, priority queues, kanban lanes) where a move must not clobber a concurrent edit",
      "The ordered substrate beneath SharedText, the collaborative plain-text DDS built on the same identity lattice",
    ],
  },
  {
    id: "text",
    name: "SharedText",
    module: "text_kernel",
    kind: "CRDT",
    onHomepage: false,
    demoHref: "/text",
    tagline:
      "A string many people can type into at once: insert, delete, and replace characters without losing anyone's keystrokes.",
    rule: "every grapheme keeps a stable identity, so concurrent insertions and overlapping edits merge instead of fighting over character offsets",
    optimistic:
      "your keystroke shows immediately in magenta; the text reflows when the sequenced order lands",
    summary: "the sequenced string reloads intact; pending edits replay on top",
    how: [
      "A shared text holds an ordered run of graphemes (user-perceived characters). You address an edit by grapheme index (insert at 6, delete 3..7, replace 0..5), but the index only records intent against your current view. Underneath, every grapheme has a stable identity, and the CRDT delta that ships is expressed against those identities, not offsets. Two typists can therefore edit the same word concurrently and still converge: an insertion lands beside the grapheme it named, and two insertions at one gap both survive in a deterministic order.",
      "Indexing is by grapheme, never by UTF-16 code unit. An emoji like 👨‍👩‍👧 or a combining sequence like é (e + ◌́) is one grapheme, one index, one identity. A cursor never splits a family emoji or strands a combining mark. The demo computes each edit as a single minimal grapheme span using Intl.Segmenter, so a keystroke becomes one insert, delete, or replace rather than a churn of code-unit diffs.",
      "Local edits apply optimistically and ride the sequenced stream as deltas; the visible string updates the instant you type. If the server rejects one it rolls back, and the remaining pending edits replay over the sequenced base. Replace is one collaborative operation (delete the span, insert the replacement at the same place), so it is a single pending entry, one wire op, one event, even across a range.",
      "Anchors are stable positions that survive concurrent edits: pin one to a grapheme's identity, keep editing around it, and resolve it back to a live index later. They are the basis for shared cursors and selections that don't drift when a neighbor inserts. The delta format is Watershed's own, built on the same identity lattice as SharedSequence rather than Fluid's SharedString merge tree.",
    ],
    useCases: [
      "Collaborative notes, captions, and comment fields edited by many hands at once",
      "Live-typed labels and single-line fields where two people may touch the same word",
      "Anything needing shared cursors or selections that stay put as neighbors type (anchors track identities, not offsets)",
    ],
  },
];

const transforms: Structure[] = [
  {
    id: "json_ot",
    name: "JsonOt",
    module: "json_ot",
    kind: "OT",
    onHomepage: false,
    demoHref: "/json-ot",
    tagline: "One shared JSON document that many people can edit at once and always agree on.",
    rule: "one shared JSON document; simultaneous edits are adjusted to fit around each other",
    optimistic: "you edit instantly; your in-flight change is adjusted as other people's confirmed edits arrive",
    summary: "the document reloads to the same value everywhere, list positions and all",
    how: [
      "Watershed's json_ot kernel is a faithful port of the ottypes json0 algebra (the operational-transform model behind ShareDB). Instead of merging keys by rule, it edits one shared JSON document with a small algebra of operations addressed by a path into the tree: set a key, insert or delete a list item, splice a string.",
      "It runs the single-op-in-flight client protocol: a client applies an edit optimistically and sends it, keeping at most one op in flight. A central server sequences every op, and concurrent ops are transformed past one another (a concurrent list insert has its index shifted), so all replicas reach identical state, indices and all. This is the other convergence family: transform rather than merge.",
    ],
    useCases: [
      "Collaboratively edited structured documents (JSON trees, outlines, form models changed by many clients at once)",
      "Cases where last-write-wins would clobber a concurrent edit but you want one shared document rather than per-key CRDTs",
      "Data already modeled as json0 operations, the algebra ShareDB uses",
    ],
  },
  {
    id: "rich_text",
    name: "SharedRichText",
    module: "rich_text_kernel",
    kind: "OT",
    onHomepage: false,
    demoHref: "/rich-text",
    tagline: "The json_ot protocol turned on rich text: three Quill editors, one document, real concurrent formatting.",
    rule: "one shared rich-text document; concurrent typing, formatting, and deletes are transformed to fit around each other",
    optimistic: "you edit instantly in Quill; your in-flight delta is adjusted as other people's confirmed edits arrive",
    summary: "the document reloads to the same text, formatting, and embeds everywhere",
    how: [
      "SharedRichText runs the same single-op-in-flight client-transform protocol as json_ot, over a different algebra: a faithful port of rich-text/quill-delta. Operations retain, insert, or delete spans of text, each optionally carrying an attribute patch (bold, color, …) or wrapping an embed (an image) instead of plain text. Positions are counted in UTF-16 code units (the same units Quill and JavaScript strings use), so the runtime and the editor never disagree about where an edit lands.",
      "Each client keeps at most one op in flight; anything typed while it's outstanding composes into a single buffered op behind it. Remote deltas arrive already advanced into the client's optimistic view, and the runtime applies them incrementally to the editor rather than replacing the whole document. Cursor and selection positions are transformed through every local and remote edit the same way the text itself is. This is Watershed's OT-backed rich text. SharedText is the CRDT-backed plain-text counterpart: it indexes graphemes by stable identity and converges by merge instead of transform.",
    ],
    useCases: [
      "Collaborative rich-text editors (Quill, and anything built on the quill-delta/rich-text algebra)",
      "Documents where formatting and embeds must survive concurrent edits, not just plain characters",
      "Teams already invested in the OT model (ShareDB-style) who want rich text alongside json_ot's structured documents",
    ],
  },
];

const coordination: Structure[] = [
  {
    id: "claims",
    name: "Claims",
    module: "claims_kernel",
    kind: "DDS",
    onHomepage: true,
    tagline: "First come, first served ownership of named slots (no takebacks).",
    rule: "the first client to claim a slot owns it; every later claim is refused",
    optimistic: "a claim only shows as yours once it has actually won, never before",
    summary: "who owns what reloads intact",
    how: [
      "A claims register assigns exclusive ownership of named slots. The first client whose claim is sequenced becomes the holder; every later claim is refused against the sequenced holder and its reference sequence number.",
      "Reads are non-optimistic by design: a filed claim never shows as the holder until it wins, so the UI can never display a claim you might lose. Magenta annotates only the in-flight claim. There is no unclaim op; to free the slots, start a fresh claims channel.",
    ],
    useCases: [
      "Exclusive resource ownership: locks, seat or room assignment, leader election",
      "Uniqueness constraints (one owner per key, arbitrated by the server)",
      "‘First one wins, no takebacks’ allocation",
    ],
  },
  {
    id: "ordered",
    name: "OrderedCollection",
    module: "ordered_collection_kernel",
    kind: "DDS",
    onHomepage: true,
    tagline: "A shared queue where the first client to grab an item holds it.",
    rule: "items come out in the order the server received them; first to grab one holds it",
    optimistic: "queue changes stay hidden until the server confirms them",
    summary: "the queue and who holds what reload intact",
    how: [
      "An ordered collection is a shared FIFO queue. Items are added, and clients acquire (dequeue) them; add, acquire, complete, and release are non-optimistic and resolve strictly in sequence order.",
      "When two clients race to acquire the same item, the first sequenced acquire holds it and the second resolves empty. The server order is the sole arbiter, so an item is never double-held.",
    ],
    useCases: [
      "Work queues and job dispatch with exactly-one-owner semantics",
      "Turn-taking and ordered task handoff between collaborators",
      "Anything needing deterministic FIFO ordering across clients",
    ],
  },
  {
    id: "tasks",
    name: "TaskManager",
    module: "task_manager_kernel",
    kind: "DDS",
    onHomepage: false,
    tagline: "Task assignment with a volunteer queue and automatic failover.",
    rule: "the first client to volunteer gets the task; the rest wait in line",
    optimistic:
      "volunteering only shows once it's confirmed; one client wins and the rest queue",
    summary: "assignments and the waiting list survive reconnect",
    how: [
      "TaskManager builds on ordered semantics to coordinate who does what. Clients volunteer for named tasks; the first sequenced volunteer is assigned and later volunteers queue behind them in sequence order.",
      "If the assignee drops, the next queued volunteer takes over automatically. It is the coordination primitive for dividing exclusive work across an unreliable set of collaborators.",
    ],
    useCases: [
      "Distributing exclusive tasks across peers (leader-per-task, sharded work)",
      "Failover assignment where a backup should take over automatically",
      "Collaborative apps dividing responsibilities across clients",
    ],
  },
  {
    id: "pact",
    name: "PactMap",
    module: "pact_map_kernel",
    kind: "DDS",
    onHomepage: true,
    tagline: "A map where a value takes effect only after everyone required agrees.",
    rule: "a value takes effect only once every required client has signed off",
    optimistic: "a pending proposal blocks competing ones until it's accepted or dropped",
    summary: "accepted values and pending sign-offs save and restore together",
    how: [
      "PactMap has Watershed's strictest coordination rule: it reaches agreement before committing. Proposing a value and sequencing that set freezes the list of clients who must sign off, and each connected client auto-submits the accept ops it owes.",
      "The value becomes accepted only once the signoff list drains. Concurrent proposals for the same pact resolve to the first sequenced one; the competitor is dropped. The design is modeled after Fluid's quorum-consensus primitive.",
    ],
    useCases: [
      "Agreement before action: schema upgrades, feature-flag flips everyone must honor",
      "Config that must be consistent across all clients before it takes effect",
      "Decisions requiring explicit quorum rather than last-write-wins",
    ],
  },
];

export const categories: Category[] = [
  {
    slug: "counters",
    name: "Counters",
    tagline: "Numbers that many hands move at once.",
    lede: [
      "Counters are the gentlest introduction to convergence, because addition does not care about order. Send each change as a signed delta instead of a new total, and simultaneous edits simply add up; there is nothing to overwrite.",
      "They climb in guarantee: a server-sequenced scalar, then a grow-only lattice that stays correct even when a delta is delivered twice, then a signed counter built from two of those lattices so it can move in both directions offline.",
    ],
    structures: counters,
  },
  {
    slug: "sets",
    name: "Sets",
    tagline: "Lists of things, as people add and remove at the same time.",
    lede: [
      "A set looks simple until two clients disagree about whether an element belongs. These are a short course in that problem: the more removal you want, the more causal bookkeeping you pay for.",
      "Start with add-only union, add irreversible tombstones, then reach the observed-remove set that lets you add, remove, and add again while staying convergent.",
    ],
    structures: sets,
  },
  {
    slug: "registers",
    name: "Registers",
    tagline: "One shared value, and three different answers to a race.",
    lede: [
      "A register is the smallest place collaboration can still go wrong: one cell, two writers, and no neutral meaning of “last.” The interesting part isn't storage. It's the rule that decides what survives.",
      "LWWRegister trusts timestamp and replica identity to select one winner without caring about delivery order. MvRegister refuses the forced choice and keeps concurrent answers until a writer who has seen them resolves them. RegisterCollection keeps every server-sequenced version so each read can choose the first uncontested write or the latest one.",
    ],
    structures: registers,
  },
  {
    slug: "maps",
    name: "Maps",
    tagline: "Keyed state that picks a winner, keeps an edit, or grows into a tree.",
    lede: [
      "Maps are where most collaborative apps keep their state, and where the choice of conflict model is most visible. Watershed's maps span that choice.",
      "SharedMap resolves JSON and encoded-handle values by server order, following the last-write-wins design used by Fluid Framework. LWWMap lets each string key's timestamp outrank a later server SN, and keeps removals as tombstones. OR-map keeps causal dots per entry so a concurrent write survives a delete. SharedDirectory makes SharedMap recursive, with hierarchical identity that survives concurrent creation and delete-then-recreate.",
    ],
    structures: maps,
  },
  {
    slug: "sequences",
    name: "Sequences",
    tagline: "Ordered lists that stay ordered while everyone rearranges them.",
    lede: [
      "Order is the hardest thing to agree on. An index is only meaningful against one version of a list. The moment two people insert, move, or delete concurrently, “position 3” names different items on different screens.",
      "Sequences resolve that by giving every item a stable identity beneath its index. Positions are how you address an edit; identities are how edits merge. Concurrent inserts at one spot both land, a move follows the item rather than the slot, and every replica converges on the same order.",
    ],
    structures: sequences,
  },
  {
    slug: "coordination",
    name: "Coordination",
    tagline: "Deciding who owns what, and agreeing before acting.",
    lede: [
      "This family arbitrates decisions rather than merging values: who holds a resource, who runs a task, what everyone has agreed to. Reads here are often non-optimistic, because showing an outcome you might lose is worse than showing nothing.",
      "They ascend from first-writer-wins ownership through FIFO queues and task failover to a quorum-consensus map that won't commit a value until every required client signs off.",
    ],
    structures: coordination,
  },
  {
    slug: "transforms",
    name: "Transforms",
    tagline: "One shared document, kept in agreement as everyone edits.",
    lede: [
      "The other families converge by rule: server order picks a winner, or a commutative merge makes order irrelevant. This family converges the other way: operational transform, where concurrent ops are rewritten to account for one another.",
      "Watershed's json_ot kernel is a faithful port of the ottypes json0 algebra with the single-op-in-flight client protocol. Every client edits one shared JSON document optimistically, a central server sequences each op, and concurrent ops are transformed past one another so all replicas reach identical state, indices and all. SharedRichText runs that same protocol over quill-delta's rich-text algebra (retain/insert/delete spans, attribute patches, embeds) for collaborative Quill editors. Both are OT-backed. SharedText, in the Sequences family, covers collaborative plain text with identity-based CRDT merge.",
    ],
    structures: transforms,
  },
];

export const structuresBySlug: Record<string, Category> = Object.fromEntries(
  categories.map((c) => [c.slug, c]),
);

/** name → { slug, id } for cross-linking the homepage field sheets. */
export const structureLinks: Record<string, { slug: string; id: string }> =
  Object.fromEntries(
    categories.flatMap((c) =>
      c.structures.map((s) => [s.name, { slug: c.slug, id: s.id }]),
    ),
  );
