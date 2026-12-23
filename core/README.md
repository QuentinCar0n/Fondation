# Core parity list: FondationKit against fondation-client-core

Date: 2026-12-23. Source: `apple/Packages/FondationKit` (FondationKit, FondationHTTP, FondationWidgetCore, FondationSpeech, FondationJumpspace) at origin/main `8e13dc08`, 394 Swift files, about 87 000 lines, all of them read. Compared with `crates/fondation-client-core` on origin/feat/android-app and origin/feat/windows-daemon.

| File | Content | Lines |
|---|---|---|
| [routes.md](routes.md) | 483 routes, events and commands of the package, then 88 daemon paths that only `apple/Apps` calls | 571 |
| [logic.md](logic.md) | 862 rule groups (711 port, 113 split, 38 native), 5 that live in the app targets, 191 stored keys | 1058 |
| [design.md](design.md) | tokens, shared components, then tables generated from the code: every SF Symbol, radius, spacing, padding, type size, animation curve | 1143 |

IDs are stable: `parts/ids.json` keeps them. To change a line, edit `parts/*.jsonl`, run `parts/check.py <slice>` (texts and lines against the code), then `parts/merge.py`. Do not edit the three files by hand, except through `parts/intro-*.md` and `parts/tail-*.md`.

## State of the core today

Done: pairing exchange, account sign in with an e-mail code, refresh, sign out, list of machines, push token (Android branch), relay tunnel with Noise and resumable mux, WebSocket stream, shell, first page of a thread, text append, truncation, offline cache, generic `dispatch_json`, `put_kv` (Android branch).

Not there: a generic HTTP call and a byte call, reading KV and settings, a generic event subscription, older pages and gaps of a thread, almost all fields of threads and items (the core keeps text and kind), attachments and turn options, bot, terminal and command output events, the direct path on the local network.

## Proposed order of the ports

Steps 0 to 6 each need the ones above them; for steps 7 to 13 see below the table. "Swift lines" is the size of the source, an order of magnitude only.

| Step | Port | Areas in logic.md (lines) | What | Blocks | Swift lines |
|---|---|---|---|---|---|
| 0 | Transport and wire | NETWORK (29), STREAM (18), PAIRING (14) | Generic `request` (JSON and bytes) and generic event subscription on both transports; 401 rule, long poll with ETag, reconnect curve, 16 ms coalescing, all stream events. Fix the three differences below first. | Every screen | 3753 |
| 1 | Models and commands | MODELS (34), COMMANDS (6), CACHE (10) | All wire types of the shell, threads, items, providers; typed commands with every field; failure texts and retry. | Every screen that shows or changes a thread | 2873 |
| 2 | Settings, texts, tokens | SETTINGS (25), TEXT (20) | Every stored key with its default (table Stored keys), the KV read and write rules (APPLOGIC-004), themes and accent math, error and time texts. | Shell, all settings pages, connection states, every themed view | 2121 |
| 3 | Thread list | ORDERING (2), THREADS (11), SEARCH (5) | Order, grouping, paging, bulk actions, search, status line. | Chat list, sidebar, project pages, search | 1097 |
| 4 | Timeline and markdown | TIMELINE (75), MARKDOWN (26), DIFF (9) | Item grouping, labels, folds, gaps, scroll memory; block parser, tables, math, highlighter; diffs. | Thread, side chat, bot conversations, file preview of markdown, diff panel | 7193 |
| 5 | Composer and sending | COMPOSER (11), OUTBOX (2), CITATIONS (4) | Queue, outbox (APPLOGIC-001), drafts (APPLOGIC-003), citations, options of a turn. | Composer, new chat, share into the app | 998 |
| 6 | Approvals and notices | APPROVALS (37), NOTICES (39), NOTIFICATIONS (2) | Cards, question forms, verbs, notice rules, answers from a notification (APPLOGIC-002). | Approval cards, inbox, banners, push, widgets that answer | 5703 |
| 7 | Account and Connect | ACCOUNT (54) | Sign in methods, devices, hosts, profile, link codes. The e-mail code sign in and the relay are done. | Account pages, connect and pairing screens, onboarding | 2650 |
| 8 | Git and files | GIT (31), FILES (42) | Pull requests, review guide, conflicts, tree, document readers, previewer choice. | Changes, pull request and issue pages, files panel, conflict window | 3969 |
| 9 | Bots, automations, memory | BOTS (89), AUTOMATIONS (8), MEMORY (7) | Models, day digest, settings patch, channel guides, automations, memory pages. | Bots pages, automations page, memory settings | 6306 |
| 10 | Usage, health, charts, widgets | USAGE (3), HEALTH (28), CHARTS (13), WIDGETS (16) | Usage rings, health maths, chart geometry, custom widgets, widget snapshot. | Usage pages, Health page, home screen widgets, tray | 4818 |
| 11 | Panels | TERMINAL (3), BROWSER (15), DEVICES (50), DESKTOP (33) | Terminal, browser, preview stream, devices, remote desktop: packet formats, control rules, reconnect. | Terminal, browser, preview, device and remote desktop panels | 8955 |
| 12 | Voice | VOICE (23) | Dictation session, journal, chunking, transcription requests, read aloud. | Dictation button, voice settings, read aloud bar | 3040 |
| 13 | Extensions, help, diagnostics | EXTENSIONS (18), MCP (6), HELP (4), DIAGNOSTICS (22), OTHER (16), DEBUG (2) | Declarative views, registry, MCP cards, help, setup guide, What's New, reports, the rest. | Extension pages, MCP cards, help, onboarding, diagnostics settings | 5859 |

Steps 0 to 2 block everything. After them, 3 to 6 make the main path (list, thread, composer, approvals) and are best done in this order. Steps 7 to 13 do not depend on each other and can run in parallel; 8 needs the diff and markdown parts of 4, 9 needs 4 and 6 for bot conversations and bot approvals.

Design tokens (design.md, first part) do not wait for the core: each app can write its theme layer now. Only the accent and contrast math should come from the core (step 2).

## Differences and traps found, to handle in the port

1. **Reconnect delays differ.** `backoff.rs` says it follows `ReconnectBackoff.swift` but gives 0.3, 1, 2, 4, 8 s. Swift gives 0.3, 2, 4, 8 s, and tries every 0.5 s during the 15 s after a working link was lost (`restartAware`), which the core does not have.
2. **No active ping.** Swift pings the socket every 5 s with a 4 s limit. The core waits for 70 s of silence.
3. **A 401 is never tried again** in the core. Swift reads the credential again and tries once.
4. **`worktree_bound` is a daemon only command**: the daemon refuses it with 403 to a client with a pairing token (`connection_scopes.rs`, `daemon_only`). The Swift code sends it to reuse a previous worktree and ignores the answer, so from a paired phone the choice is lost in silence. Android always uses a pairing token or the tunnel. To settle with the daemon before the port. The Mac settings page for ACP agents (`SettingsAcp.swift:252`) sends `provider_session_bound`, which has the same limit.
5. **Many screens need a full access link.** `/api/kv`, `/api/bots`, `/api/memory`, `/api/device-connectors`, `/api/health-data`, `/api/github-app` and others refuse a client token with fewer scopes. Settings kept in KV are not readable with a limited link: the pages need the state "no permission".
6. **Remote desktop settings and answers** pass only with the API token of the host. The Windows app next to its daemon must use that token, not a pairing token.
7. **The markdown parser is not CommonMark**: numbered lists restart at 1, there is no horizontal rule, no setext title, no indented code, no HTML, and `#word` without a space is a title. A ready-made library would draw other results: port the parser with its tests.
8. **Citation offsets count Swift characters** (grapheme clusters), not UTF-16 units. Kotlin and C# strings count otherwise: compute them in the core.
9. **Drafts, the message outbox and the settings write queue are in `apple/Apps`**, once per app. They are added here as APPLOGIC-001 to 005.
10. **Custom widget nodes**: the package has the model only. The node types are in `crates/fondation-remote/src/widgets/spec.md` and the renderer in `apple/Apps/FondationMobile/Shared/CustomWidgetRenderer.swift`.
11. **French left in the English UI**: `rssMegabytes` writes "Mo" (`Models.swift:53`). 1:1 would copy it. Suggested: "MB" on all platforms.
12. **413 of the 862 rule groups have no Swift test that we found.** Their port must bring new tests, written from the rule text.

## How the list was checked

- Every Swift file has at least one line. No file is without content, so there is no "no user-visible content" list.
- A script compared each quoted text with the source and each line number with its file. The English texts that no line holds are log lines, identifiers, MIME types, or preview sample data.
- Another script took every path literal of the package and looked for it in routes.md: none is missing. All daemon and account routes exist in the Rust and Go route tables. One line, `GET /{list url}?wait=25`, is a pattern for several lists, not a route.
- Scopes come from the daemon's own rules, applied by script. They are read from the code, not tried against a running daemon.
- About 50 lines were compared by hand with the code. No wrong value was found in them. The line numbers of two slices (bots, and health with speech and widgets) were first wrong and were corrected.

## Not proven

- "Core today" was read from the code of the two branches. The integration branch `feat/platforms` was not looked at.
- The Health Connect equivalents in the health lines are proposals, not checked against its documentation.
- The routes of the second table of routes.md have no body and answer: they belong to the mobile and mac lists.
- The tables generated from the code count literals. A value computed at run time is only in the component lines.
