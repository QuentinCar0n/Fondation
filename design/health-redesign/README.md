# Health redesign (2026-12-15)

Setup (opt-in) screen and Home tab of the Health page, Mac first, iPhone kept consistent.

## Captures

- `before/`, `after/`: a separate Debug build (bundle id `com.ultra.fondation.mac.healthdesign`) against a
  throwaway daemon (temporary data dir, port 7611). `setup-*` (Health off), `home-empty-*` (on, no data),
  `home-data-*` (400 synthetic days sent to `/api/health-data/sync`), dark and light. The windows were not
  key, so native controls in `before/` render inactive.
- `after/full/`: full-length stills from the Debug render hook (`FONDATION_RENDER_HEALTH`), including the
  bottom of the setup screen and the iPhone layout.

## Setup

- Hero: gradient heart tile, title, one value line, centered.
- The three promises as compact cards (in a row on Mac, stacked on iPhone).
- "Agents may read": count ("12 of 14 categories allowed"), All/None control, categories grouped by
  section (Activity, Heart, Sleep, Body Measurements, Mindfulness, Workouts) with a per-group All/None,
  each category a selectable tile (colored icon, name, check). Replaces the ragged switches.
- Next-step note, "Turn on Health", and a "How sync works" link that shows the two-step explainer.

## Home

- No data: a two-step explainer (iPhone, then this Mac) with an animated link, numbered steps and
  "Waiting for the first sync". Animation is paused with Reduce Motion and in stills.
- With data (Mac): "Trends", every metric as a tile (value, unit, 7-day change, 30-day chart from
  `HealthSparkChart`). The iPhone keeps the section cards.
- Suggestions in a wrapping grid (3 columns on Mac, 2 on iPhone) instead of the clipped carousel.

## Files

`FondationKit/Health/HealthSetup.swift` (new), `HealthHome.swift` (new), `HealthPage.swift`,
`HealthTabs.swift` (opt-in moved out), `FondationMac/Sources/HealthSnapshots.swift` (empty Home render).
