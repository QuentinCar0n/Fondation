# Changelog

All notable changes to Fondation are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). The version lives
in the `VERSION` file; `scripts/release/bump-version.sh` propagates it to Cargo and Xcode.

## [Unreleased]

### Added

- **Start a chat with the Action button.** One press opens a new chat that is already listening. New
  "Dictate Chat" and "New Chat" controls also go in Control Center and on the Lock Screen.
- **Fondation in Siri and Shortcuts.** Open a chat, send a message, start a task, allow or decline a
  request, and read what is running, on the iPhone, the iPad and the Mac. Allowing or declining always
  asks that it is you. Every action and link is in the help page "Siri, Shortcuts and the Action button".
- **The plan stays with you when you write.** Send a message while the agent still has steps to do,
  and its plan moves under your message as "Plan from before your last message" until the agent posts
  a new one. The plan card has a new design: every step in view on the Mac, one row that opens with a
  tap on the iPhone.
- **Claude shows its plan too.** Claude's own task list appears as the plan of the chat, as Codex's
  already did.
- **See how your Mac is doing.** The new Vitals extension shows its CPU, memory, disk, network and
  sensors, live. Open "Mac vitals" from New tab on the Mac, or from the chats list on the iPhone and
  the iPad. It measures only while its screen is open. Turn it off in Settings > Extensions.
- **Clean what agents leave on your Mac.** With the Salvor app installed, its extension shows the space
  that agents and apps leave behind, on the Mac, the iPhone and the iPad. Nothing goes before you
  approve the list.

### Changed

- **New license.** Fondation is now proprietary, all rights reserved. The source stays public to read. Versions already
  published under FSL-1.1-MIT keep that license, including its change to MIT.
- **Settings are easier to scan.** Explanations moved behind one info button at the top of each
  page, on the Mac, the iPhone and the iPad, and subtitles that only repeated the title are gone.
  States, errors, consequences and where your data goes stay on the page.

### Fixed

- **The Dock and app icon badge counts only what is left to read.** A request you already answered,
  and the notices of an archived or deleted chat or of a closed pull request, no longer stay in
  the count.
- **The plan is there when you open a long chat.** An agent that works for long on one step no longer
  leaves its plan above the part of the chat that opens first, with Claude and with Codex.
- **Code is monospaced again in replies on the iPhone and the iPad.** The font setting replaced it.
- **Usage fills the iPhone screen when there is no limit to show.** Black bands stood on both sides.
- **"Relaunch Mac app" on the iPhone tells the right state at the end.** It could say for a moment
  that the relaunch was done and the app closed.
- **Settings fits a small window on the Mac.** The General page no longer pushes the sidebar and the
  Close button out of view.

## [0.2.0] - 2026-12-21

First public release.

Fondation runs the coding agents you already use, such as Claude Code and Codex, on your Mac and
gives them one native app. Start a thread on your Mac, follow it and approve the next step from
your iPhone or iPad. Everything stays on your machines: no account is required.

### Added

- **Chats with your agents.** Threads with Claude Code and Codex (and any ACP agent) on your Mac:
  plans to approve, permission cards, diffs, files, terminals, checkpoints to roll back to, and
  hand-off from one agent to another.
- **iPhone and iPad companion.** Pair a phone or a tablet with a QR code from Settings > About >
  Mobile app. Follow every thread, answer questions and approve steps from anywhere.
- **Several accounts.** Add more than one Claude or Codex account, pick the account for each new
  thread, and set a limit in Settings.
- **Central memory.** One memory shared by every agent and every account: what you tell Fondation
  to remember, about you, a project or one chat, reaches the agent at the start of each turn,
  within a small budget. At the end of a turn, agents propose what they learned; nothing is kept
  until you approve it in Memory > Pending. Import your existing Claude Code memories, CLAUDE.md
  and AGENTS.md, and the conversation backup keeps an encrypted copy. Search finds memories by
  meaning, in every language, with a small model downloaded once (about 135 MB); on Intel Macs
  it finds them by their words only.
- **Coordinator chats.** Turn on Coordinator Mode in a chat's menu and the agent can start
  sub-agents that work in the background. Each sub-agent has a live card in the chat, answers its
  questions above the composer, and opens as a chat of its own.
- **Queue or steer.** A message sent while the agent is working either steers the running turn or
  waits for the next one. Fondation decides for you, or you choose in Settings > Chat > While the
  agent is running; a queued message says why and can steer now in one tap.
- **Dictation in the background (iPhone).** Dictation keeps going from the Home Screen and other
  apps, with Stop, Pause and Resume in the Live Activity, and keeps every word even when the app is closed during a take.
  When a dictation ends in a chat, Fondation offers to turn it into issues.
- **Apple Mail (Mac).** Settings > Connectors > Apple Mail lets agents search and read your mail,
  only in the accounts you choose.
- **Bots.** A bot works on your Mac on its own, on a schedule or on demand, asks before sensitive
  steps and stops the moment you say so. One tap stops every bot.
- **Jumpspace.** See and control your Mac screen from your iPhone or iPad. It is a built-in
  extension, on by default; turning it off hides it everywhere and never changes the remote
  control permission.
- **Extensions.** Settings > Extensions lists the built-in extensions and lets you turn each one on
  or off.
- **Usage tracking.** See how much of each agent's usage limits you have left, on the Mac and the
  iPhone, and resume threads automatically when a limit resets.
- **Pull requests and issues.** Open, review and follow GitHub pull requests and issues next to the
  threads that work on them.
- **Automatic updates.** The Mac app checks for updates once a day and installs them after
  checking their signature (Fondation > Check for Updates…, or Settings > About). The command
  line daemon updates with `fondationd update`, with rollback.
- **Easy install.** A signed and notarized DMG for the Mac app, and `install.sh` for the
  `fondationd` daemon on macOS and Linux. The Mac app starts its own daemon on first launch, with
  nothing to configure.

### Changed

- License: Functional Source License 1.1, MIT future license (`FSL-1.1-MIT`).
- Bigger text and more room in conversations, a calmer working row while a chat runs, and running
  agents that read at a glance.
- Remote desktop sets itself up in one click on the Mac, step by step.
- Health on the iPhone works without the Mac, and syncs with it when it is back.

### Fixed

- Chats get their automatic title from your first message again.
- A question or a plan takes one answer, however fast you tap, and stays usable when the answer
  does not reach your Mac.
- Dictation never loses words, even when the final text comes back empty.
- Usage says when its limits are not fresh instead of passing old figures as current.
- Stop on a permission card now always stays stopped. Under load the agent could finish the turn
  after Stop, which brought the thread back to "Completed" and refused the next message for a
  moment with "thread is busy".

## 0.1.0 - 2026-12-11 (internal, not published)

### Added

- First internal version: `fondationd` daemon and CLI, macOS and iOS apps.

[Unreleased]: https://github.com/QuentinCar0n/Fondation/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/QuentinCar0n/Fondation/releases/tag/v0.2.0
