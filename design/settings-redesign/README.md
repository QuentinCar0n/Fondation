# Mac Settings redesign (2026-12-15)

Reference: a desktop chat app's Settings window (title bar, flat sidebar with grouped outline icons,
flat rows with thin separators, filled grey controls, blue switches). Fondation keeps its own pages,
wording and settings.

## Captures

All captures are from a separate Debug build (bundle id `com.ultra.fondation.mac.settingsdesign`)
talking to a throwaway daemon on port 7591 with a temporary data directory.

- `before/`: the 28 old pages, dark and light (`before-<old-slug>-<scheme>.png`).
- `after/`: the 11 new pages, dark and light (`after-<page>-<scheme>.png`).
- `extras/`:
  - `reference-vs-after-dark.png`: the reference next to General.
  - `sidebar-before-after-{dark,light}.png`: old sidebar (25 entries in cards) next to the new one (11 entries).
  - `search-microphone-{dark,light}.png`: sidebar search finds settings by name and highlights them.
  - `deeplink-old-voice-slug-dark.png`, `deeplink-old-scheduled-slug-dark.png`: old page ids open the merged page scrolled to that section.
  - `merged-account-bottom-dark.png`, `merged-threads-projects-bottom-light.png`: merged pages scrolled to the end.
  - `account-unavailable-{dark,light}.png`: Account when the keychain is unreadable (Debug hook `FONDATION_SETTINGS_ACCOUNT_UNAVAILABLE=1`).

## Information architecture

| New page | Sections (old pages, in order) | New slug |
| --- | --- | --- |
| Account | Fondation Connect, Remote control, Security and login, Secrets | `account` |
| General | General, Labs, Keybindings | `general` |
| Notifications | Notifications | `notifications` |
| Appearance | Appearance | `appearance` |
| Chat & voice | Chat, Voice | `chat-voice` |
| Providers & tools | Customize (overview, widgets, skills), Providers, MCP servers, Connectors, Memory | `providers-tools` |
| Threads & projects | Threads, Projects, Worktrees, Scheduled tasks | `threads-projects` |
| Git & pull requests | Source control & issues, Diffs & pull requests | `git` |
| Browser & devices | Browser, Devices, SnapShots | `browser-devices` |
| Data & storage | Storage and diagnostics, Data controls | `data` |
| About | About | `about` |

Every old slug still works (`FONDATION_SETTINGS_PAGE`, palette jumps, in-app links): it opens the page
that holds the section and scrolls to it. Only the first project scope bar of a page is shown.

## Components

`SettingsComponents.swift`: `SSection` (alias `SettingsSection`), `SRow` (alias `SettingsRow`, with
`.badge(_:)`), `SSegmented` (short `SPicker` choices inside a row become segmented automatically),
`SBadge`, `SHighlightedText`, filled `sField` / `sButtonFill`, 36x20 switch.
