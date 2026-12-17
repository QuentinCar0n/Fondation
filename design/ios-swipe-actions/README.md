# iOS chat-row swipe actions

Captured on the iPhone simulator (iOS 27.2) in dark mode against a seeded scratch daemon.

- `before-labeled-capsules-claude-dark.png`: labelled capsules (Snooze, Archive); the row title slides off-screen.
- `claude-dark-trailing.png` / `codex-dark-trailing.png`: swipe left shows Snooze (orange) and Archive (indigo, full swipe).
- `claude-dark-leading.png` / `codex-dark-leading.png`: swipe right shows Settle (green, full swipe).

These are native SwiftUI `.swipeActions`, icon-only, with UIKit system tints (`MobileSwipeTint` in `MobileChatsList.swift`).
The primary action (Settings > Thread rows > Swipe actions > Full swipe, Settle by default) leads.
Archive and the second button trail.
