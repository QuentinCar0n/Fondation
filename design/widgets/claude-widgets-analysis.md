# Claude "Make your own widgets": analysis and Fondation design

Date: 2026-12-15. Sources: the Claude widget builder skills (`anthropic-skills:iphone-widget-builder` and
`anthropic-skills:android-widget-builder`, read in full), the onboarding screens described in the task, and a
web search. Public information is thin: the Claude help center only documents the older built-in "new chat /
voice" widget (support.claude.com article 10263469). Everything below about custom widgets comes from the
skills, which are the instructions the model itself follows when it builds a widget.

## 1. What the user sees in Claude

- Onboarding sheet: "Beta" badge, title "Make your own widgets", a collage of sample widgets, three rows
  ("Put what you check every day on your Home Screen. Trip countdowns, tides, unread mail.", "Updates from
  Gmail, Slack, and more.", "Any color or layout you ask for."), buttons "Browse templates" and "Not now".
- Templates gallery: world clocks, tide chart, trip countdown with a "Check in" button, sprint status,
  "Workout today" with a "Done" button, unread counts with page arrows and a refresh button.
- The user asks in a chat ("make me a widget that..."). The model builds it, checks it, and publishes it as a
  private artifact. The user then adds the "Claude" widget on the Home Screen and picks that artifact.
- Requirements stated by the skill: iOS 26.4 or later and a recent Claude app.

## 2. Widget definition format

Not a declarative JSON tree. A widget is a small artifact made of:

- `widget.js`: JavaScript (ES2022, no DOM, no imports) run by the app in JavaScriptCore. It assigns a global
  `widget = { layout, initialState, refreshMinutes, load(ctx), render(ctx), timeline(ctx), relevantNow(ctx),
  actions: {...}, leftOut }`.
  - `render(ctx)` is pure and synchronous and returns ONE node tree built with constructor functions:
    `VStack`, `HStack`, `ZStack`, `Grid/GridRow`, `Spacer`, `Divider`, `Text` (also live
    `{date, style: timer|relative|time}`), `Icon` (Phosphor icons, not SF Symbols), `Image` (remote, max 8),
    shapes and `Path`, `Gauge`, `Progress`, `Chart` (bar/line/area/point), `Dots` (heat maps), `Button`,
    `Toggle`, `Link`, `List` with `Header` (the host paginates rows itself: the "arrows" in the unread template).
  - Every node takes a common set of SwiftUI-like props (font, weight, color, padding, frame, background,
    cornerRadius, privacy, accentable, transition, animation...).
  - `ctx` gives `state` (JSON, 64 KB), `family` (small, medium, large, extraLarge), `width/height`, `now`,
    `locale`, `timeZone`, `units`, `loadError`.
- `widget.json`: metadata (`name`, the original `prompt`, `look`, `hosts` allow list for fetch, `location`,
  `settings: []`, `connector`, `updates`).
- Optional `data.json` (written by a scheduled task) and generated `index.html` / `preview.json` (preview page).

The app hosts a generic SwiftUI interpreter for that tree inside WidgetKit, so one Claude widget extension can
show any number of different widgets.

## 3. How the model authors it

A long, strict skill drives the model: art direction (`look.json`: level, motif, 4 ideas, palette), then the
code, then `check.mjs`, a Node checker that runs the code in every family, simulates taps and later days, lays
the tree out like iOS, checks contrast in light and dark mode, tinted mode, list paging, dead ends, budgets
(400 nodes, 300 lines), and renders picture sheets the model must review. Only a passing build can be
published, as a private artifact created from a dedicated artifact type. The model asks at most one question
(which connector), and none about settings: a widget has no settings, values are constants in code.

## 4. Data refresh

Three mechanisms, declared in `widget.json` `updates`:

- `clock`: no data, the picture follows the clock. Live `Text` timers that iOS animates itself, or
  `timeline(ctx)` entries rendered ahead of time (60 at most).
- `poll`: `load(ctx)` runs at each timeline reload (every `refreshMinutes`, minimum 5 to 15, iOS decides the
  real time) and calls `fetch()` (https, allow-listed hosts, 10 s, 100 per run), `location.current()`,
  `connector.call()` (ONE connector of the user's Claude account: Gmail, Slack, calendar, issues...), or
  `claude.ask()` (30 a day). It runs on the phone, in the widget, with the app closed.
- `routine`: a scheduled task of the user's Claude account (a full Claude session with tools) runs on a
  schedule and republishes `data.json`, which the widget reads at its next reload.

A failed `load()` keeps the last state and the host overlays one line that says so.

## 5. Interactivity

`Button({action, args})` and `Toggle({isOn, action})` become App Intent buttons. On a tap the host runs the
named JS action (which mutates `ctx.state`, may `await widget.load(ctx)`, or send a POST), saves the state,
renders again and WidgetKit animates the change. `Link(url)` opens an https URL (the owning app, else Safari).
Buttons that cannot act are `hidden: true` (drawn dim, take no tap) so layouts never jump. Writes through a
connector only when asked and always with a verb ("Archive all 5").

## 6. Sizes

small 162x162, medium 342x162, large 342x358, extraLarge 342x554 (iPad and iOS 27). Fixed "layout 2"
geometry; 16 to 20 pt padding; content budget small 122x122 etc. Each family is its own design (small: hero
and one line; medium: value with its shape or 2 to 3 rows; large: hero plus chart plus rows). Lock Screen
families are handled too (accessory).

## 7. Templates gallery and onboarding

The gallery is a set of finished widgets (each a published artifact) the user can add or ask Claude to
change. "Not now" dismisses the sheet; the sheet is a one-time beta introduction.

## 8. What Fondation copies, and how it differs

Fondation is not a single model with an artifact store; it is a daemon (`fondationd`) that runs many provider
agents (Claude, Codex, ACP...) and phone and Mac apps that connect to it. So:

| Claude | Fondation |
| --- | --- |
| `widget.js` run in JavaScriptCore on the phone | Declarative JSON spec (`FondationWidgetSpec` v1), no code on the phone. Any provider can write JSON; the daemon validates it; the phone only interprets a tree. |
| Artifact per widget | Daemon resource `widgets.json` in the data dir, REST API `/api/widgets` |
| Model + `check.mjs` | Any agent through the `fondation-widgets` MCP server (`widget_spec`, `widget_templates`, `widget_list`, `widget_get`, `widget_save`, `widget_preview`, `widget_delete`); the daemon validates (families, node count, depth, actions, sources) and returns errors the agent fixes |
| `load()` on the phone, `fetch`, connectors | Sources resolved by the daemon: `static`, `http` (GET JSON with a pointer), `command` (shell command on the Mac, JSON or text stdout), `fondation` (threads running and waiting, usage). Connectors such as Gmail and Slack reach a widget through a command or an HTTP source the agent writes, not through a Claude account connector. |
| `routine` (scheduled Claude session) | The daemon ticker refreshes each widget every `refreshMinutes` (minimum 5). Scheduled agent tasks can also rewrite a widget through the MCP tools. |
| Push of new data | The app pulls `/api/widgets` on launch, foreground and every 60 s while active, writes the App Group cache and reloads timelines; the widget extension also fetches the daemon itself at each timeline reload, so it stays fresh with the app closed on the same network. |
| JS actions | Declarative actions: `set` (state key to a value), `toggle`, `increment`, `refresh`, `command` (run on the Mac), `open` (URL). Buttons run an App Intent in the extension that POSTs `/api/widgets/{id}/actions/{name}`, applies the state change locally at once and reloads. |
| Phosphor icons | SF Symbols (native to WidgetKit, no font to ship) |
| One "Claude" widget kind, artifact picked per instance | One "Custom widget" kind with an App Intent configuration that picks a saved widget |
| Templates are artifacts | Templates are built into the daemon (`/api/widgets/templates`), installed with one tap or opened in a chat to customize |

Not copied: art direction pipeline, picture review, contrast checker, Lock Screen families, `extraLarge`,
location, `claude.ask`, remote images, `Dots`, `Path`. The validator covers structure and limits only.

## 9. Visual system of the Fondation renderer

The phone draws every widget with one renderer (`apple/Apps/FondationMobile/Shared/CustomWidgetRenderer.swift`,
`CustomWidgetTheme.swift`), so the look lives in the renderer and in the templates, not in each spec.

- Themes: 12 curated palettes (`paper`, `midnight`, `ocean`, `sunset`, `forest`, `lime`, `grape`, `sand`, `rose`,
  `graphite`, `sky`, `mint`), each with a light and a dark gradient ground, an ink, a tint and an `onTint`.
  `ink2` and `surface` are derived from the ink, so tiles and secondary text always sit in the same family.
- Textures: optional `grain`, `dots` or `lines`, drawn in one Canvas pass at very low opacity.
- Type scale: eyebrow 11 semibold uppercase (tracking 1.2), detail 13, body 15, stat 17 to 28 rounded, hero 44 to
  72 bold rounded with negative tracking, monospaced digits and `contentTransition(.numericText())`.
- Spacing: 4 pt grid; 16 pt padding inside the widget; tiles 12 pt radius; widget corners continuous.
- Marks: Swift Charts with a gradient area under a smooth line, a "now" or "last" point with a dashed rule, a
  dashed goal line, capsule bars; rings and capsule bars with equal track and fill widths; an analog clock face
  (Canvas) that dims at night; SF Symbols in multicolor, hierarchical or palette rendering.
- Home Screen modes: `containerBackground` carries the theme ground; in the tinted (accented) mode the ground
  goes away, the hero, rings, bars and charts are `widgetAccentable`, and tiles fall back to a primary wash.
- Templates (9): World clocks, Weather (Open-Meteo), Tide chart (NOAA), Trip countdown with Check in, Sprint
  status, Workout today with Done, Water with minus and plus, Unread with page arrows and refresh, Agents at
  work. Each has its own small, medium and large design.

## 10. Report: what matches Claude, what differs

Matches:
- The "Beta: Make your own widgets" sheet, with its three lines, "Browse templates" and "Not now", and a tilted
  grid of real template widgets as the hero. It is a half-height sheet (medium, then large), grabber visible,
  Liquid Glass on iOS 26, form sheet on iPad.
- A templates gallery, one sheet per template with its three sizes, "Add widget" and "Customize in chat".
- The template set: world clocks, tide chart, trip countdown with Check in, sprint status, workout with Done,
  unread counts with arrows and refresh.
- Any agent writes a widget in chat; buttons run App Intents in place on the Home Screen; small, medium, large.

Differs:
- The format is declarative JSON (no JavaScript), validated by the daemon; agents author it through the
  `fondation-widgets` MCP tools that every provider gets, not through a Claude-only skill.
- Data is read on the Mac by the daemon (HTTP, shell commands, Fondation state) and pushed to the phone, so a
  widget reads Gmail, Slack or GitHub through the CLIs the user already has, not through Claude connectors.
- Taps change state on the phone at once and the daemon saves them; a `command` action can run something on the
  Mac. There is no `claude.ask` or location source yet.
- Lock Screen families are not offered yet. The Mac lists and manages widgets in Settings.
