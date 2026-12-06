# Design

Visual system for the watershed website (`website/`). Register: brand.

## Theme: "Photorevised survey quadrangle"

The site is styled as a USGS-style survey sheet. The metaphor is foundational:
on photorevised quadrangles, magenta overprint marks revisions not yet
field-checked — on this site, magenta marks *pending, unsequenced* state, and
ink marks state the server has sequenced. Every decorative element maps to a
real protocol concept (contours labeled with server sequence numbers, the
architecture drawn as a geological cross-section, the coverage table as a
surveyor's ledger).

## Color (OKLCH, light theme only)

| Token | Value | Role |
| --- | --- | --- |
| `--bg` | `oklch(100% 0 0)` | pure white sheet |
| `--surface` | `oklch(96.2% 0.005 340)` | alternate section band |
| `--ink` | `oklch(23% 0.004 260)` | neutral map black: body text, borders, sequenced state (16.9:1 on bg) |
| `--muted` | `oklch(45% 0.004 260)` | neutral gray: secondary text (7.4:1) |
| `--overprint` | `oklch(55% 0.21 340)` | magenta brand / pending fills, large text (5.5:1) |
| `--overprint-deep` | `oklch(44% 0.185 340)` | magenta at body sizes (8.6:1) |
| `--waterline` | `oklch(50% 0.12 245)` | water blue: links, water linework, "converged" (6.0:1; white on it 6.0:1) |
| `--contour` | `oklch(58% 0.095 58)` | survey brown: terrain linework (4.4:1, graphics) |
| `--contour-faint` | contour at 40% | regular contours, bedrock hatching |
| `--contour-deep` | `oklch(48% 0.095 55)` | brown at text sizes: SN labels, code strings (6.75:1) |
| `--hairline` / `--hairline-faint` | ink at 22% / 11% | rules, grid paper |

Strategy: **Committed** — magenta is the brand color; white text on magenta
fills. The palette is the inks of a USGS quadrangle: black (ink) for the
frame, borders, grids, and text; blue (waterline) for water and links; brown
(contour) for terrain linework; magenta for revisions. No other hues. Each ink differs from the others in lightness as well as
hue: black stays neutral (no blue tint) so water blue never reads as a
slightly different black.
Magenta has exactly two jobs:

- **Brand:** primary-action fills (`.cta-primary`), the focus ring, text
  selection, and the frame legend. The hero's primary button leads to the
  live demo; GitHub is the quiet link beside it.
- **Pending:** unsequenced or unverified state (demo values, deltas, the
  cut-link state, the "not yet" rows of the proof ledger, and the hero's one
  dashed "pending" contour).

Everything else stays off magenta, so the demo's "magenta = not yet
confirmed" lesson is never contradicted. Ink = sequenced/confirmed, labels,
inline code, current-page marks, and button hovers. Waterline = links, link
hovers in navigation, and headline emphasis ("downstream." reads as
converged). The hero headline carries the demo's color code: "upstream."
in magenta (edits start there, pending) and "downstream." in water blue. Body links rest in waterline and hover to ink. Brown = terrain:
the hero contours (index contours heavier, with brown SN labels, since a
sequenced number is not pending), the cross-section layer lines, and the
bedrock hatching. One hero contour is the exception: a dashed magenta line
labelled `pending`, the edit upstream the server has not sequenced yet. It
sits on row 3 (the highest row still in view up to 2560px-wide windows, as
the field is cropped top and bottom) with no SN-labelled contour above it,
and fades in after the sequenced field draws. The OG card
(`scripts/og-image.mjs`) draws the same field. The frame, registration crosses, panel borders, and grid
paper stay ink, as on a real quad. Syntax: keywords ink bold, functions ink
bold, types waterline bold, strings and numbers brown, comments muted
italic, parameters ink. Kind
tags: DDS ink, CRDT waterline, OT muted (the tag text carries the kind).

## Typography

- **Archivo Variable** (`@fontsource-variable/archivo/wdth.css`): the width
  axis is the voice. Display/headings at `font-stretch` 115–122%,
  weight 620–650; body at normal width.
- **JetBrains Mono**: code, data, and the `.annot` map-margin annotation style
  (uppercase, 0.07em tracking, 0.8125rem). Contextual alternates are enabled
  for Gleam's multi-character operators.
- Display: `clamp(2.7rem, 5vw + 1.35rem, 5.4rem)`, line-height 0.99,
  letter-spacing −0.025em. H2: `clamp(1.85rem, 2.2vw + 1.1rem, 2.9rem)`.
  Body 1.0625rem / 1.65, measure ≤62ch.

## Sheet grammar

The page is wrapped in a neatline border with registration crosses at the
corners and mono margin annotations above/below the frame (`Sheet.astro`).
This frame-level grammar is the *only* place kicker-style labels live;
sections themselves get plain headings — no per-section eyebrows.

## Motion

- Tokens: `--ease-out-quart`, `--ease-out-expo`; 130ms feedback / 240ms state
  / 700ms entrance.
- Hero contours draw in via `stroke-dashoffset` keyframes; headline rises.
  The dashed pending contour fades in instead (its dash pattern replaces the
  draw-in dasharray). Under reduced motion the hero zeroes its delays so the
  whole field lands at once.
- **Live sequencing** (`hero-sequence.js`): while the hero is in view, the
  pending contour gets sequenced on a loop: after ~3.6s its dashes close and
  it turns terrain brown with the next SN (`SN 1141`, then `1142`, …), holds
  ~2.6s, settles into the field as a regular contour, and a new dashed
  pending edit fades in. Timers count only active time (in view, tab shown,
  not paused). A **Pause motion** control (`.field-pause`, lower-right of the
  hero) stops both the sequencing and the drift, since endless motion beside
  text needs a stop (WCAG 2.2.2). It stays hidden without JS and under
  reduced motion, where the pending line is static.
- After draw-in the contour field keeps flexing slowly (`hero-drift.js`):
  path geometry is re-derived from the shared generator
  (`contour-field.js`) with a two-frequency ~5px vertical drift, amplitude
  ramped from zero so the JS takeover never jumps. ~26fps, paused
  off-screen via IntersectionObserver, skipped (and reset to static)
  under reduced motion.
- Scroll reveals (`src/scripts/motion.js`) animate *visible-by-default*
  content with WAAPI at trigger time — nothing is hidden if JS fails.
  Variants: `rise` (up) and `settle` (strata settle downward).
- Demo ops travel as dots (magenta toward the sequencer, ink outward).
  Counter-family sheets keep client paper above the transport layer so
  moving labels never cover the totals or pending deltas. On first reveal
  the demo submits one scripted op so convergence is witnessed
  without interaction (skipped after user input). Under reduced motion the
  scripted op still runs — dotless and without the reveal delay — so the
  visitor lands on `SN 1` and a populated op log instead of an inert rig:
  the alternative to motion is the outcome, not absence.
- Global `prefers-reduced-motion` rule collapses all CSS animation to end
  state; scripts return early.

## Components / conventions

- Panels and tables: 1px `--ink` borders, no border-radius, no shadows —
  everything sits flat on the sheet like printed linework.
- Structure-family plates show their descriptions first. **Try the live demo**
  is a solid ink action in each plate header. It collapses the description and
  reveals the matching live view as a downward-opening panel; **Close demo**
  reverses the transition. One shared rig moves between plates without
  resetting kernel state. Structures with dedicated demo pages keep their
  links.
- Architecture cross-section: keep target-specific facades/runtimes/transports
  in the left/right columns (`watershed_beam`/`runtime_beam`/`aquamarine` vs
  `watershed`/`runtime`/`transport_js`); keep `runtime_core`, `channel`,
  `wire`, and kernel modules in the shared bedrock layer.
- "Stamps" (`.stamp`, `.pure-stamp`): mono uppercase in a 1.5px
  `currentColor` box, rotated ~2deg, like a hand inspection stamp.
- **Cut link** (`.link-btn` on Client B, homepage demo): severs B from the
  sequencer. B keeps editing optimistically (magenta pending grows); sequenced
  ops headed for B are held at the sequencer; B's sends park locally. Restore
  replays catch-up first, then resubmits — the reconnect story witnessed live.
  While cut, B's card border goes dashed magenta and the status stamp reads
  `Link cut`. B's card always carries a two-line note under its header:
  idle it says what Cut link does (muted); cut it reports parked ops (magenta
  italic). The reserved lines keep the rig from moving when the link toggles.
  The map badge counts pending *keys* (`1 key pending`) while the status
  counts held *writes* (`2 writes to resubmit`). A map write that replaces
  another client's write its author never saw logs `· overwrites #NN`.
- **Gauge strip** (`.gauge-strip`, map and counter-family demos): below 1080px the stacked
  rig can't show action and evidence together, so an in-flow recorder precedes
  the full rig: per-client mono gauge values (magenta italic while pending),
  a key naming the gauges in column order, and a race button proxy. It never
  covers the client controls. Counter-family views show each client's total
  and pending delta, with a mode-specific race label. It mirrors the active
  replicas' DOM via MutationObserver, never a separate model of kernel state.
- **Guide race**: actions and convergence status precede the real boards.
  Below 1080px the boards remain side by side, with the sequencer beneath.
  Narrow screens reduce panel gutters. The notes-only lesson omits unused
  vote tallies at every size; note text, authors, counts, and pending state remain.
  Animation speed and jitter live in the native **Clock settings** disclosure.
- **Field atlas**: family choices precede the secondary reading routes.
  The hub introduces its taxonomy, then immediately offers a family to open.
- **Search accelerator**: Ctrl+K (Cmd+K on Mac) opens the search sheet with
  its input focused. The index advertises the shortcut; editable fields,
  modified alternatives, and handled events keep their native keys.
- The field-notes toggle lives with the merge-rule copy above the rig, next to
  where its panel appears (`rig.before`), not down in the control bar. A small
  question-mark stamp explains the annotations on pointer hover; the checkbox
  receives the same explanation through `aria-describedby`.
- Demo gauges are river gauges: values clamp at 0 and each row's `−` disables
  at the floor. Reset/race writes are clamped the same way.
- Bedrock hatching: `repeating-linear-gradient(-45deg, …)` diagonal in
  `--contour-faint`, confined to a lower rail so the shared-core text sits
  on uninterrupted paper.
- Astro scoped styles don't reach JS-created elements — use `:global()` for
  anything rendered from `demo.js`.
- The demo imports the real compiled kernels from
  `../../../build/dev/javascript/watershed/watershed/{map_kernel,pn_counter_kernel,or_map_kernel,or_set_kernel,g_set_kernel,two_p_set_kernel,claims_kernel,register_map_kernel,fifo_work_queue_kernel,pact_map_kernel}.mjs`
  plus the runtime counter channel and lattice modules
  (`lattice_counters/{pn_counter,g_counter}`, `lattice_core/replica_id`)
  (`gleam build --target javascript` runs via `predev`/`prebuild`).
- The demo hosts all twelve DDS/CRDT sheets on one sequencer/SN stream, like DDSes
  sharing a container. A segmented picker (`.dds-picker`, radios styled as
  printed cells; checked cell = solid ink; stacks into a legend column below
  640px) swaps the replica view between the shared map (gauge table), the
  shared counter, the G-counter inspection tally, the PN counter, the OR-map
  stockpile ledger, OR-set markers, G-set permanent benchmarks, 2P-set retired markers, claims, registers,
  FIFO work queue, TaskManager, and pact map; all kernels stay live
  regardless of which is shown. Counter-family pending state is a *delta*,
  annotated in magenta beside the value
  (`Δ +8 unsequenced`). The race button relabels per structure — map races
  show last-write-wins, counter races converge on the sum, PN races converge
  on fill − cut, OR-map/OR-set races   show add-wins observed-remove, G-counter races show per-replica max merge, G-set races
  show grow-only union, 2P-set races show permanent tombstone wins, claims races resolve first-writer-wins, register races
  preserve LWW versions, ordered races give the first acquire the queued item,
  TaskManager races assign then queue volunteers, and pact races accept the
  first quorum proposal — and counter/PN/OR-map reset is compensating CRDT
  growth rather than an overwrite.
- The PN counter is framed as an **earthwork balance** (cut & fill, yd³):
  the CRDT's two monotone tallies print as a `fill Σ / cut Σ` ledger under
  the signed net value, with mono `cut`/`fill` margin labels flanking the
  buttons. Each client is replica-identified (`client-a`/`client-b`) and
  boots from a baseline summary built under a `survey-baseline` replica —
  the same `from_summary` path a reconnecting client takes. PN mode adds a
  **Re-deliver last delta** button (hidden in other modes, disabled until a
  PN delta is sequenced): the sequencer re-sends the last sequenced delta
  with no new SN, the merge absorbs it, and the op log prints the duplicate
  as an italic muted non-event (`#04 again cut −5 yd³ · absorbed`) —
  idempotency witnessed live, which the op-based counter could not survive.
- The G-counter is framed as an **inspection tally**:
  each client owns one monotone count (`A Σ` / `B Σ`) and the total is their
  sum. Increment controls only add; the race files independent A/B increments,
  and duplicate replay shows pairwise-max merge absorbing a re-delivered delta.
- The OR-map is framed as a **stockpile & borrow-pit ledger**:
  `spoil-north`, `borrow-pit-7`, and `wash-fill` rows carry signed yd³
  tallies. Striking a row hides it with muted strikethrough linework; re-open
  submits a `+0` delta, making the retained tally visible again. Its race is
  the add-wins proof: A strikes an observed pile while B logs a concurrent
  delivery, and the row survives with every logged yard. OR-map mode also
  shares the duplicate-delta replay affordance with PN mode.
- The 2P-set is framed as a **retired marker ledger**:
  `stake-3`, `gate-pin`, and `silt-flag` rows print active, unplaced, or
  retired state. Retire is irreversible: the race files A retiring `stake-3`
  while B concurrently re-places it, and the tombstone wins on every replica.
  Reset tears off a fresh surveyed ledger because no compensating op can shrink
  a tombstone set.
- Claims are framed as **duty stations** (`north-levee`, `spillway-gate`,
  `pump-house`) on a claim sheet: first writer wins, write-once
  (`claim_once` only — CAS re-claim is an explicit non-goal for the demo).
  Reads are **non-optimistic**, so the holder cell always prints in ink and
  a filed claim never shows as the holder — magenta annotates only the op in
  flight (`claim filed · outcome unknown`, dashed underline on the `—`), the
  inverse of the other views where magenta marks an optimistic value.
  Claiming a committed slot is refused locally and synchronously (`already
  claimed — nothing sent`: no dot, no SN, note self-clears). The deferred
  outcome resolves at `ack_local`: a losing claim leaves a persistent
  magenta margin note (`lost — A holds it`) and logs an overprint-italic
  non-event (`#06 rejected — spillway-gate held · first writer wins`). Ops
  print their `reference_sequence_number` in the log (`claim north-levee → A
  (ref 0)`), fed from a per-client last-delivered SN. Baseline pre-claims
  `pump-house` by `Survey` via `from_summary` (persisted seq numbers keep
  CAS honest after load). Claims have no unclaim op, so reset tears off a
  fresh sheet — both replicas reload the baseline summary locally — guarded
  by an epoch counter that makes the sequencer drop claims still in flight
  (otherwise a reset mid-flight would commit on one replica and fail to ack
  on the other).
- The FIFO work queue is framed as a **task queue**: queued work prints in
  FIFO order, acquired jobs move into a held-job row with their owner (`A`/`B`),
  and add/acquire/complete/release are non-optimistic until sequenced. Its race
  reloads a one-item queue, then both clients acquire; the first SN holds the
  task and the second resolves `QueueEmpty` on every replica.
- The pact map is framed as a **quorum pact board**: accepted values print in
  ink, pending proposals print in magenta with an `awaiting A + B` signoff
  annotation, and every sequenced set auto-submits the accept ops each connected
  client owes. Its race files two concurrent proposals for the same pact; the
  first sequenced set freezes the signoff list and the competing set is dropped
  while the accepted value converges after both accepts.

## Site-wide conventions

- One name per section: the structure catalog is the **Field atlas** in the
  top nav, breadcrumbs, and footer. Dedicated demo pages light Field atlas in
  the nav (`alsoMatch` in `src/data/navigation.ts`); `/sharedtree` lights
  Models and `/patterns` lights Guide.
- A **Skip to content** link precedes the sheet index on every page.
- Below 760px, the **Sheets** button discloses the full primary index.
  Contextual navigation stays visible; Escape closes the index and returns
  focus to the button. Desktop and no-JavaScript views keep the links visible.
- Code figures and the install line get a **Copy** button
  (`src/scripts/copy-code.ts`).
- **Search** (`/search`) uses Pagefind, indexed by `postbuild`. Only the
  sheet body is indexed (`data-pagefind-body`); breadcrumbs and the Ecosystem
  footer are ignored. The dev server has no index. The input has a visible
  label and readable placeholder; query hints and Guide / Field atlas links
  provide a route onward when nothing matches or the index cannot load.
- The install line pins the commit the site was built from
  (`src/data/pin.ts`: `WORKERS_CI_COMMIT_SHA`, else `git rev-parse HEAD`).
- Annotations that list Gleam identifiers use `.annot--code`, which keeps
  their real case.
- Hero SN labels hide below 73rem, where they would run under the headline
  and lede.
