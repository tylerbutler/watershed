---
name: Watershed
description: A photorevised survey sheet for collaborative data structures.
colors:
  bg: "oklch(100% 0 0)"
  surface: "oklch(96.2% 0.005 340)"
  ink: "oklch(23% 0.004 260)"
  muted: "oklch(45% 0.004 260)"
  overprint: "oklch(55% 0.21 340)"
  overprint-deep: "oklch(44% 0.185 340)"
  overprint-faint: "oklch(55% 0.21 340 / 0.13)"
  waterline: "oklch(50% 0.12 245)"
  waterline-faint: "oklch(50% 0.12 245 / 0.35)"
  contour: "oklch(58% 0.095 58)"
  contour-faint: "oklch(58% 0.095 58 / 0.4)"
  contour-deep: "oklch(48% 0.095 55)"
  hairline: "oklch(23% 0.004 260 / 0.22)"
  hairline-faint: "oklch(23% 0.004 260 / 0.11)"
  syntax-punctuation: "oklch(40% 0.004 260)"
typography:
  display:
    fontFamily: '"Archivo Variable", "Archivo", system-ui, "Segoe UI", "Helvetica Neue", sans-serif'
    fontSize: "clamp(2.7rem, 5vw + 1.35rem, 5.4rem)"
    fontWeight: 640
    lineHeight: 0.99
    letterSpacing: "-0.025em"
  headline:
    fontFamily: '"Archivo Variable", "Archivo", system-ui, "Segoe UI", "Helvetica Neue", sans-serif'
    fontSize: "clamp(1.85rem, 2.2vw + 1.1rem, 2.9rem)"
    fontWeight: 620
    lineHeight: 1.08
    letterSpacing: "-0.015em"
  title:
    fontFamily: '"Archivo Variable", "Archivo", system-ui, "Segoe UI", "Helvetica Neue", sans-serif'
    fontSize: "1.3125rem"
    fontWeight: 600
    lineHeight: 1.2
  body:
    fontFamily: '"Archivo Variable", "Archivo", system-ui, "Segoe UI", "Helvetica Neue", sans-serif'
    fontSize: "1.0625rem"
    fontWeight: 400
    lineHeight: 1.65
  label:
    fontFamily: '"JetBrains Mono", ui-monospace, "SFMono-Regular", Menlo, monospace'
    fontSize: "0.8125rem"
    fontWeight: 400
    lineHeight: 1.65
    letterSpacing: "0.07em"
  code:
    fontFamily: '"JetBrains Mono", ui-monospace, "SFMono-Regular", Menlo, monospace'
    fontSize: "0.85rem"
    lineHeight: 1.7
    fontFeature: '"calt" 1'
rounded:
  square: "0"
  flow-label: "4px"
  sequencer: "999px"
  flow-dot: "50%"
spacing:
  2xs: "0.25rem"
  xs: "0.5rem"
  sm: "0.75rem"
  md: "1rem"
  lg: "1.5rem"
  xl: "2.5rem"
  2xl: "4rem"
  section: "clamp(4.5rem, 9vw, 8.5rem)"
  sheet-gutter: "clamp(0.75rem, 2.5vw, 2rem)"
  content-pad: "clamp(1.25rem, 4.5vw, 4.5rem)"
components:
  button-primary:
    backgroundColor: "{colors.overprint}"
    textColor: "{colors.bg}"
    rounded: "{rounded.square}"
    padding: "0.8rem 1.6rem"
  button-primary-hover:
    backgroundColor: "{colors.overprint-deep}"
    textColor: "{colors.bg}"
  button-quiet:
    textColor: "{colors.waterline}"
  button-quiet-hover:
    textColor: "{colors.ink}"
  button-race:
    backgroundColor: "{colors.bg}"
    textColor: "{colors.ink}"
    rounded: "{rounded.square}"
    padding: "0.65rem 1.2rem"
  button-race-hover:
    backgroundColor: "{colors.hairline-faint}"
  button-reset:
    backgroundColor: "{colors.bg}"
    textColor: "{colors.muted}"
    rounded: "{rounded.square}"
    padding: "0.65rem 1.2rem"
  button-reset-hover:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.ink}"
  input-revision:
    backgroundColor: "transparent"
    textColor: "{colors.ink}"
    typography: "{typography.body}"
    rounded: "{rounded.square}"
    padding: "{spacing.xs}"
    width: "100%"
  navigation:
    textColor: "{colors.muted}"
    typography: "{typography.label}"
  tag:
    textColor: "{colors.muted}"
    rounded: "{rounded.square}"
    padding: "0.18rem 0.5rem"
  client-card:
    backgroundColor: "{colors.bg}"
    textColor: "{colors.ink}"
    rounded: "{rounded.square}"
  picker-cell:
    rounded: "{rounded.square}"
    padding: "0.55rem 1.15rem"
  picker-cell-selected:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.bg}"
---

# Design System: Watershed

<!-- impeccable:design-map -->
Map: website/
Full: .impeccable/design-full.md (read a section when you need its detail)

## Overview

**Creative North Star: "Photorevised survey quadrangle"**

Precise, fluid, grounded. Use a white survey sheet, expanded Archivo headings,
and state-bearing linework. Tokens above come from
`website/src/styles/global.css`.
[Full guidance](.impeccable/design-full.md#overview).

## Colors

Magenta overprint marks brand actions and unconfirmed state; neutral ink marks
confirmed data. Water blue marks links and convergence cues; survey brown
marks terrain. Keep the source OKLCH values.
[Roles and variants](.impeccable/design-full.md#colors).

## Typography

Use Archivo Variable for headings and body, JetBrains Mono for code, data,
and sheet annotations. Preserve the width axis and narrow-screen adjustments.
[Hierarchy and usage](.impeccable/design-full.md#typography).

## Layout

Keep the neatline frame, registration crosses, bounded reading measures, and
component-owned responsive behavior.
[Layout and breakpoints](.impeccable/design-full.md#layout).

## Elevation & Depth

Use flat paper, ink rules, and tonal bands. Picker grid shadows draw strokes;
they do not lift cards.
[Depth rules](.impeccable/design-full.md#elevation--depth).

## Shapes

Use square panels and controls. Keep capsules and rounded operation marks
local to the transport illustrations.
[Shape exceptions](.impeccable/design-full.md#shapes).

## Components

Reuse printed controls, ruled panels, native radio pickers, and inspection
stamps. Preserve keyboard focus, readable state labels, and reduced-motion
outcomes. Live-panel previews and extension tokens are in
`.impeccable/design.json`.
[Component guidance](.impeccable/design-full.md#components).

## Do's and Don'ts

Preserve semantic inks, readable fallbacks, and source-backed code figures.
Avoid generic SaaS, dark-terminal, editorial-magazine, or beige styling.
[Full guardrails](.impeccable/design-full.md#dos-and-donts).
