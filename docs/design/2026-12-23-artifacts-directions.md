# Artifacts on the phone: three directions

Date: 2026-12-23. Status: waiting for the owner's choice. Issues #30, #31, #32, media look of #29.
Mockups: `design/artifacts/index.html` (switch direction, appearance, text size, theme).

## What exists today

Swift files are in `apple/Packages/FondationKit/Sources/FondationKit/`.

- `MobileThreadAHtmlRender.swift:9`: a live web view in the thread, with no visible title or type. Height is already reserved. Full screen has a title and a close button only.
- `MobileThreadAHtmlRender.swift:104`: no rule for outside links. MCP apps already ask first (`TimelineMcpCards.swift:278`).
- `crates/fondation-remote/src/mcp_bridge/html_visual.rs:191`: each `html_render` call creates a new item. No artifact id, version, type or "creating" state.
- `crates/fondation-mcp/src/lib.rs:642`: the tool gives agents no design rules.
- Media: three different looks (`MarkdownImageBlock.swift:129`, `MarkdownVideoPreview.swift:249`, `MarkdownThreadB2Media.swift:454`).

## The three directions

**1. Cover.** A large still picture, then one line: title and type. Three artifacts make one large and two half cards. Versions are compared one above the other. Artifacts use the existing data visual language. Media use the same card.
Cost: medium. Risk: a card is about 265 pt tall, and pictures must be made again when the theme or text size changes.

**2. Index.** An 80 pt row: thumbnail, title, type. The page behind it is editorial, with New York headlines and thin rules. Compare is a list of changes. Video and audio become rows.
Cost: low for the row, high for the change list, which the agent must write. Risk: the preview is too small to answer anything, and serif in the default theme breaks the current type rules.

**3. In place.** No card. Charts and tables are native and touchable inside the answer. Compare draws the old version as an outline. Media run edge to edge.
Cost: high, since every block needs a data format and a native version per platform. Risk: free HTML pages still need a second design, and touches can conflict with scrolling.

## Recommendation: 1, Cover

It works for every artifact, including free HTML. Still pictures should keep long threads smooth. It shows the result without a tap, reuses `DataVisuals`, and gives artifacts and media one shape. Take one idea from direction 3: tap and hold a block to ask for a change there.

## Proposed answers

| Issue | Question | Answer |
|---|---|---|
| #30 | Large preview or compact row? | Large; half size from the second artifact on |
| #30 | Interactive in the conversation? | Only after opening |
| #31 | Point at a part? | Yes, by block, as a second step |
| #31 | A page with all artifacts? | Yes, later, from the full list; no new tab |
| #32 | App look or editorial? | App look; serif only in the warm theme |
| #32 | First three kinds? | Chart, table, short report |

## What the work touches

**Daemon.** Artifact id, kind, versions and state on `HtmlVisual` in `fondation-protocol`, readable by older apps. `html_render` accepts an id to update. Versions are stored outside the timeline page. Design rules go through `SessionMcp.notes`, which already reaches Claude, Codex and ACP sessions; the native bots engine needs its own check.

**FondationKit.** One card with a fixed height, a snapshot cache keyed by version, theme and text size, one viewer, one media card. A CSS token sheet made from `FStyle` and `DataPalette`, updated while open, with an opt-out. Link confirmation. A test page for every block.

**Apps.** iPhone and iPad: zoom transition, swipe to close from the top of the page, share, copy, save. Mac: same card and tokens, viewer in a window. Android and Windows follow the same protocol.

## Checks and limits

- Checked by script in three themes, light and dark, at 100, 135 and 190 % text: no text clipped by its container. Text contrast is at least 4.5:1 (send button not measured).
- VoiceOver, motion and scroll speed need the real app. The page is a drawing: glass is approximated and gestures do not run.
- "Atelier" is the planned name of the warm theme (stored id `claude`). Its accent is too light for small text (3.9:1), so links use a deeper step. The app needs the same.
