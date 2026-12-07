# Design System: Watershed

## Overview

**Creative North Star: "Photorevised survey quadrangle"**

Use a photorevised survey quadrangle as the visual reference for `website/`.
On white paper, neutral ink defines the sheet, water blue marks links, and
survey brown draws terrain. Magenta overprint connects the map's unverified
revisions to pending edits in the live demonstrations. Make those relationships
visible through labels, linework, and state changes.

Keep the treatment precise, fluid, and grounded. Use a flat printed sheet,
with ink rules and tonal bands rather than lifted cards. Controls should feel
printed and precise: square buttons, ruled panels, inspection stamps. Preserve
the exclusions confirmed in `PRODUCT.md`: generic SaaS styling, dark-terminal
styling, editorial-magazine styling, and cream or beige presentation.

**Key Characteristics:**
- White survey paper, a neatline border, and registration crosses.
- Expanded Archivo headings beside readable, normal-width body text.
- Magenta pending annotations that resolve into confirmed state.
- Mono labels for data, code, and sheet navigation.

Source paths below are repository-relative. Shared tokens come from
`website/src/styles/global.css`; component-specific styles remain in their
Astro files. The `DESIGN.md` frontmatter records current values, not a second
CSS theme.

## Colors

Use the inks of the survey sheet, preserving the source's OKLCH values and
alpha variants. The sidecar's synthesized tonal ramps are preview aids,
not additional shipped tokens.

### Primary

- **Magenta overprint** (`overprint`): brand-action fills, focus outlines,
  large pending emphasis, and the hero's upstream edit.
- **Deep magenta overprint** (`overprint-deep`): pending text at small sizes,
  disconnected controls, and experimental-software notices.
- **Faint magenta overprint** (`overprint-faint`): selection and caution washes.

### Secondary

- **Water blue** (`waterline`): links, CRDT family marks, sequencer labeling,
  and the hero's downstream emphasis. Body links hover to ink.
- **Faint water blue** (`waterline-faint`): CRDT tags in the structure picker.

### Tertiary

- **Survey brown** (`contour`): index contours and architecture boundaries.
- **Faint survey brown** (`contour-faint`): regular contours and bedrock hatching.
- **Deep survey brown** (`contour-deep`): sequence-number labels, code strings,
  and numeric literals.

### Neutral

- **White sheet** (`bg`): page, panels, and reversed action text.
- **Alternate sheet band** (`surface`): reading notes, file labels, and quiet
  hover surfaces.
- **Map ink** (`ink`): body text, confirmed values, frames, and selected cells.
  Keep it neutral enough to remain distinct from water blue.
- **Margin gray** (`muted`): annotations, secondary prose, and inactive controls.
- **Ink rules** (`hairline`, `hairline-faint`): dividers and grid strokes.
- **Punctuation ink** (`syntax-punctuation`): code delimiters and punctuation.

**The Semantic Inks Rule.** Use magenta for brand emphasis and unconfirmed
state, ink for confirmed data, blue for links and convergence cues, and brown
for terrain. Pair state colors with text, dashes, or other visible marks.

## Typography

**Display and body:** Archivo Variable, with the sans-serif fallbacks in the
frontmatter. **Labels and code:** JetBrains Mono, with system monospace fallbacks.
`website/src/layouts/Sheet.astro` imports the Archivo width axis and the mono
regular, italic, and bold faces.

Use the frontmatter hierarchy as the shared baseline. Display headings use
expanded width (122%); document H2s use 118%, and document H3s use 110%.
Component headings vary with their role: structure-plate H2s use weight 630,
width 116%, and line-height 1.05. Body copy stays at normal width.

Paragraphs default to a 62ch maximum; document prose extends to 66ch.
Annotations use uppercase and tracked mono. Preserve identifier case with
the code-annotation variant. Enable contextual alternates for code.

**The Width Is Voice Rule.** Use Archivo's width axis for heading character,
not monospace body copy. On narrow screens, reduce display width and size
before allowing long headings to overflow. The homepage switches at 30rem
to `clamp(1.9rem, 8vw, 2.7rem)` and width 110%; family sheets have their own
observed narrow-heading treatment.

`website/src/styles/code-theme.ts` assigns bold ink to keywords and functions,
bold blue to types, brown to strings and numbers, muted italic to comments,
and muted ink to operators. Use that theme instead of a dark code panel.

## Layout

`website/src/layouts/Sheet.astro` wraps content in a one-pixel ink neatline
with registration crosses. Keep frame annotations at the sheet margins.
Do not add a repeated kicker above each section heading.

Use the shared spacing scale and fluid section padding from the frontmatter.
Reading and demo containers commonly stop at 68rem; the search column stops
at 52rem. Keep prose measure separate from the wider panel grid. Reading
blocks use the shared document-body styles in `website/src/styles/global.css`.

Responsive rules belong to the component that needs them:
- At 760px and below, the primary index becomes a Sheets disclosure;
  contextual navigation remains a horizontal scrolling row.
- At 640px and below, the demo picker becomes a single-column legend.
- At 1080px and below, the main demo stacks its replicas and sequencer;
  the gauge recorder keeps the race and its evidence together in normal flow.
  Embedded rigs also stack at a 52rem container width.
- At 73rem and below, the hero hides contour labels that would collide with
  the headline. At 720px and below, its contour mask moves to the lower band.
- Use coarse-pointer rules for larger controls rather than treating viewport
  width as a proxy for touch input.

Keep the recorder in flow, retain room for pending annotations, and allow
preformatted code to scroll horizontally. Inline identifiers may wrap.

## Elevation & Depth

Use a flat printed sheet: ink rules and tonal bands, with no lifted-card
shadows. White panels sit within the same paper plane. Hatching and contour
boundaries describe architecture; they do not imply floating surfaces.

**The Flat Sheet Rule.** Keep depth in borders, bands, and linework. The
picker's hard one-pixel `box-shadow` strokes close its cell grid; they are
rules, not elevation. Do not remove them under a blanket ban on shadows.

The matching stroke recipe appears in `.impeccable/design.json`. The source
is `website/src/components/Demo.astro`.

## Shapes

Use square corners for sheet frames, reading panels, fields, and buttons.
Inspection stamps use a thin current-color border (1.5px) and a small rotation
of about two degrees. Structure stamps and architecture stamps rotate in
opposite directions in their respective components.

Keep the existing exceptions local to the transport illustration: rounded
sequencer capsules, circular operation dots, and small rounded labels.
Their radii appear in the frontmatter; they are not a general card style.

## Components

### Buttons and links

The homepage primary action uses white text on magenta, with a deeper
magenta hover and a small active scale (0.97). The quiet action remains a
blue text link. Demo Race uses white paper with an ink border; Reset uses
a lighter border and muted text. Both use a small active scale.

Family-sheet demo toggles are solid ink actions, turn blue on hover, and
reverse to a white control while expanded. Their focus ring is blue with
a three-pixel offset. Elsewhere, the global focus treatment is a two-pixel
magenta outline with a two-pixel offset.

Use disabled opacity (0.45) for the demo controls that implement it.
Do not invent an error or loading color system beyond the shipped states.

### Inputs and fields

Revision fields use a transparent background, a thin hairline border,
inherited body type, and square corners. Preserve visible labels and the
global keyboard-focus outline. Native ranges use an ink accent.

Search uses Pagefind with sheet colors, ink borders, and zero corner radius.
`website/src/pages/search.astro` provides a visible label, query help, and
a readable fallback when the production index cannot load.

### Navigation

`website/src/components/SheetNavigation.astro` uses tracked mono labels.
Muted links hover blue; the current page uses ink and an underline. Below
the mobile breakpoint, Sheets controls the primary index; Escape closes it
and returns focus to the toggle. Without JavaScript, the links remain visible.
Ctrl+K or Cmd+K follows Search except when an editable control needs the keys.
Route grouping comes from `website/src/data/navigation.ts`.

Keep the lowercase `watershed` wordmark. Capitalize product names in prose
and assistive text as required by `AGENTS.md`. Preserve Field atlas and the
other protected navigation names.

### Panels, stamps, and structure picker

Client panels use white paper and a one-pixel ink border, with a ruled
header and room for status notes. A cut link uses dashed deep-magenta
linework and a text status; pending values and deltas keep their annotations.
Confirmed values print in ink. Non-optimistic structures annotate the
in-flight request without presenting an unconfirmed holder as confirmed.

Structure stamps distinguish DDS in ink, CRDT in blue, and OT in muted ink;
the text still names the family. Picker tags have their own source-defined
variant colors. The picker uses native radio inputs, keeps arrow-key focus,
and reverses the selected cell to white on ink.

`website/src/components/StructureCategory.astro` presents a description
before opening its live panel. Preserve the shared rig when moving between
plates so a layout transition does not reset its state.

### Source figures and install lines

Render quoted source through `website/src/components/SnippetBlock.astro`,
using the generated manifest. Keep file labels, white code panels, ink
borders, and readable captions. `website/src/scripts/copy-code.ts` supplies
Copy controls; `website/src/data/pin.ts` resolves the install commit.

### Contours, architecture, and motion

`website/src/components/Hero.astro` uses survey contours with one dashed
magenta pending line. Its sequence loop closes that line's dashes, applies
the next sequence number, and settles it into the terrain. The Pause motion
control stops sequencing and drift; the scripts also pause offscreen and
when the tab is hidden. Keep the static pending alternative under reduced
motion. The social card at `website/scripts/og-image.mjs` uses the same
contour generator.

`website/src/components/ArchitectureStrata.astro` separates target-specific
facades, runtimes, and transports from the shared core. Keep brown stratum
boundaries and confine bedrock hatching to its lower rail.

Use the source motion tokens for feedback, state changes, and entrances;
their values appear in the sidecar. `website/src/scripts/motion.js` reveals
content only at trigger time, so content starts visible when scripts fail.
Demo operations travel toward the sequencer in magenta and outward in ink.
Under reduced motion, preserve the resulting state and its evidence without
requiring the travel animation. Scripts need their own reduced-motion
handling alongside the global CSS override.

## Do's and Don'ts

### Do:

- **Do** preserve the white sheet, neutral ink, and source OKLCH tokens.
- **Do** pair pending color with readable state labels or line patterns.
- **Do** use Archivo width for headings and mono for code, data, and annotations.
- **Do** preserve keyboard focus, native control semantics, and visible fallbacks.
- **Do** keep reduced-motion outcomes and pause controls for continuous motion.
- **Do** render quoted source through the generated snippet manifest.

### Don't:

- **Don't** introduce generic SaaS, dark-terminal, editorial-magazine, or beige styling.
- **Don't** turn the sheet's flat panels into rounded, lifted cards.
- **Don't** use magenta as an unrelated decorative accent.
- **Don't** hide readable content until an animation script succeeds.
- **Don't** add per-section kickers or uppercase real code identifiers.
- **Don't** let mobile evidence overlays cover the controls they explain.
