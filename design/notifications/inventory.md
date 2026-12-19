# Notifications: inventory and model

Status: 2026-12-15. Covers the Mac app (`apple/Apps/FondationMac`), the iOS app
(`apple/Apps/FondationMobile`), the shared package (`apple/Packages/FondationKit`) and the daemon
(`crates/fondation-remote`).

## Why

Notices repeated or showed when nothing happened: the same turn failure three times, a banner that
never went away, a pill on launch for a connection that was only starting. Each surface decided on
its own, with no dedupe, no memory of what the user dismissed, and no idea that the user was
looking at the other device.

## The model (FondationKit)

One decision for every surface. A source builds a `NoticeDraft` and submits it to
`NoticeCenter.shared`; `NoticeEngine` (a pure value type, `NoticeModel.swift`) decides.

| Rule | What it does |
| --- | --- |
| Dedupe | Same key and same occurrence (for example the run id) is the same event: dropped. |
| Coalescing | A repeat of an open notice (approval, question), or inside the category window, updates the existing notice: count + 1, banner refreshed, no new alert. Windows: finished 60 s, failed 10 min, error and PR 5 min, machine health 1 h. |
| Rate limit | At most 3 system alerts per category and 5 overall per minute. The rest stay in the history. |
| Auto-expiry | Banners leave after: info 4 s, finished and PR 8 s, error and machine health 12 s, failed 20 s. Approval and question stay until answered (`resolve`). |
| Persistent dismissal | "Mute this notice for 1 hour" (key) and "Don't notify for this thread" (thread), stored. |
| Current thread | The thread on screen, app in front, never notifies and is marked read. |
| Other device active | App in the background and another device in use: history and badge only. |
| Focus and quiet hours | Quiet hours drop the sound. The system applies Focus to the notifications; approvals and questions are Time Sensitive. |
| Preferences | Per category toggles, system on or off, sound, in-app banners, muted threads and projects. |

Priorities: low (info), normal (finished, error, PR, machine health), high (approval, question,
failed). The highest priority banner shows first.

Keys (`NoticeKeys`): `attention:<thread>`, `finished:<thread>`, `failed:<thread>`,
`limit:<thread>`, `pr:<repo>#<n>`, `host:<kind>`, `notice.<id>` (iOS pill notices). The system
notification identifier is the key, so a repeat replaces the delivered notification instead of
stacking a new one, and reading the thread removes it.

Sources (`NoticeSources.swift`): `NoticeThreadWatcher` (thread run states, shared by Mac and iOS,
first list is a baseline so nothing fires on launch), `NoticePullRequestWatcher` (checks failed or
passed, approved, changes requested, review requested; only the user's pull requests, first list is
a baseline).

### Cross-device

Daemon `notice_presence.rs`, RAM only:

- `PUT /api/notifications/presence/{device_id}` `{platform, active, viewing_thread_id}`: heartbeat
  every 30 s and on every app state or thread change. Returns the snapshot.
- `GET /api/notifications/presence`: devices (stale after 75 s counts as away) and read marks.
- `POST /api/notifications/read` `{thread_id, device_id}`: the user read the thread on this device.

`NoticePresenceSync` (FondationKit) feeds the peers into `NoticeCenter`. Before a background alert
it refreshes the snapshot when older than 10 s. A turn that finishes alerts only the device the user
is not looking at. When a thread is read on one device, the others withdraw their delivered
notifications and mark the notices read (a read older than a notice leaves that notice alone).
The Mac counts as away when it is not frontmost or idle for 2 minutes. An iPhone that is suspended
clears on its next run (foreground, background refresh).

### Push to mobile

Daemon `mobile_push.rs`, account service `push.go`, iOS `MobilePush.swift`:

- The iPhone registers its APNs token with the Fondation account and tells the machine (its
  `notifications.devices.<id>` registration) its account device id, `push`, `pushTitles`,
  `liveActivities`, muted threads and the UTC offset of its quiet hours.
- On a turn finished, failed, usage limit, approval or question, the machine stays quiet while any
  app is active (same presence as above), then asks the account service to push to each phone
  whose toggles allow it. Text: "Turn finished in <project>", or the thread title with "Show thread
  titles" on. Quiet hours drop the sound. Collapse id = notice key, so a push replaces the local
  notification of the same key.
- The presence snapshot carries `remote_push`: in the background the iPhone then records these
  categories in its history without a local system alert (`NoticePreferences.remoteCategories`).
- The Live Activity of the running turn gets a push token: the machine moves it to "Needs your
  answer", back to "Working", and ends it.
- Off without the APNs key on the account service (`503 push_not_configured`).

## Inventory

Legend: Dedupe, Dismissal, Persistence, Settings describe the state after this change.

### System notifications and sounds

| Surface | Platform | Trigger | Dedupe | Dismissal | Persistence | Settings |
| --- | --- | --- | --- | --- | --- | --- |
| Turn finished | Mac, iOS | Thread leaves a working state for idle, completed or settled (not interrupted) | NoticeCenter (key per thread, run as occurrence, 60 s window) | Read the thread anywhere, notification actions | History | Turn finished toggle (iOS: "Finished runs", T3 "Only when a thread needs you") |
| Approval needed, question | Mac, iOS | Thread enters awaiting input or approval; subagents and side chats too | Open notice coalesces until answered | Resolved when answered (withdrawn everywhere), Approve, Deny, Reply actions on iOS | History | Needs approval toggle (iOS: approvals and questions apart) |
| Turn failed, usage limit | Mac, iOS | Thread failed or paused on a usage limit | 10 min window, count shown "(3)" | Resolved when the thread runs again | History | Errors toggle |
| PR and CI updates | Mac, iOS | Daemon cached PR list every 5 min: checks failing or passing, approved, changes requested, review requested | Key per PR, occurrence per change, 5 min window | Read, mute | History | Pull request and CI updates toggle |
| Machine health | iOS (pill source) | Host pressure kind appears | Key per kind, one per hour | Pill "Dismiss notice" (until clears, 1 hour, tomorrow) | History | Machine health toggle |
| Browser intervention | Mac, iOS | Agent browser needs the user (`BrowserInterventionNotifier`, PreviewStream.swift) | Identifier per request | System | None | Not routed (rare, request scoped) |
| Sound only | Mac | "Sound only" mode | Same decision as the system alert | | | Delivery picker, Sound switch |
| Device connector attention | Mac | `NSApp.requestUserAttention(.criticalRequest)` for a device approval (DeviceConnectors.swift) | Per request | Approve or deny | None | Not routed |

### Live Activities and Dynamic Island (iOS)

| Surface | Trigger | Dedupe | Dismissal | Persistence | Settings |
| --- | --- | --- | --- | --- | --- |
| Turn Live Activity (`MSTurnActivity`, `FondationTurnLiveActivity`) | Latest running thread on the connected machine | One activity at a time, updated on phase change only | Ends 5 min after the turn ends | System | Live Activity Updates switch |
| Dictation Live Activity | Dictation recording | One per session | Ends with the session | System | Voice settings |

Not routed through NoticeCenter: they show progress, not events.

### In-app banners and toasts

| Surface | Platform | Trigger | Dedupe | Dismissal | Persistence | Settings |
| --- | --- | --- | --- | --- | --- | --- |
| NoticeCenter banner (`NoticeBanner`, `NoticeBannerHost`) | Mac, iOS | Another thread finished, failed, needs approval, PR update, while the app is in front | NoticeCenter | Close, Open, context menu mute 1 h or thread | Auto-expiry per category | In-app banners switch |
| Thread banners above the composer (`ThreadBannerStack`: reconnect line, version, snoozed or settled, delegated, workspace missing, stopping, branch changed, subagent waiting, goal, usage limit, message not sent, error) | Mac | Thread state | Each view, plus `NoticeStackLimit`: one visible, "+N more" unfolds the rest | Per banner | Per banner (branch: DismissalStore) | None |
| Branch changed notice | Mac | `BranchChangeNotice.evaluate` | Per thread and branch pair | Dismiss, persisted | UserDefaults | Owned by another agent (false positive fix) |
| Turn failure card | Mac, iOS timeline | Failed turn | Owned by another agent (redesign) | | | |
| Connection pill, reconnect line | Mac, iOS | Daemon unreachable after 3 s | One at a time | Clears on reconnect | None | Owned by another agent (transport) |
| Toasts (`ToastCenter`, bottom right) | Mac | 96 call sites: copy failed, clone progress, device approval, provider updated, slow requests, errors | Identical visible toast: count "(2)" and a fresh timer instead of a copy; max 4 | Close, timeout (5 s default) | None | None |
| NoticeCenter fallback banner | Mac | Same as banner, when no thread composer is on screen | NoticeCenter | As banner | As banner | In-app banners |
| Notice pill (`MobileNoticePill`) | iOS chats list | Pill notices (errors with details), machine pressure, NoticeCenter banners when no composer host is shown | One visible plus "+N", same id refreshes in place | Swipe up, details sheet | Pill notices until dismissed | Machine health switch |
| Reconnect banner, error banner, connection failed pill | iOS thread | Connection state, last error | One at a time | Dismiss error | None | Owned by another agent |
| Usage limit card, ChatGPT limit card, child input pill, queue pill | iOS thread | Thread state | Per thread | Actions | None | None |

### Badges

| Surface | Platform | Source | Settings |
| --- | --- | --- | --- |
| Dock badge | Mac | NoticeCenter unread count | Dock badge switch |
| App icon badge | iOS | NoticeCenter unread count | System badge permission |
| Sidebar unread dot | Mac | `snoozes.isUnread` (manual "Mark unread") | None |
| Notification history unread count | Mac settings, iOS sheet and settings | NoticeCenter | None |

### Haptics

| Surface | Platform | Trigger |
| --- | --- | --- |
| NoticeCenter high priority banner | iOS | Approval, question, failure while in front (one haptic per new notice, none for repeats) |
| Notice pill | iOS | New top pill notice (not for NoticeCenter banners, which already played) |
| Success haptics (copy, save, connect) | iOS | Local actions, not notifications |

## Settings

- Mac: Settings > Notifications (`SettingsNotifications.swift`): system notifications mode (Off,
  Notifications only, Sound only, Notifications with sound), Sound, In-app banners, Dock badge, one
  toggle per category, other devices and their state, history (click opens the thread, mark all
  read, clear). The two old rows of General moved here.
- iOS: Settings > Notifications (`MobileSettingsNotifications.swift`): permission, device
  notifications, only when needed, Live Activities, per event toggles plus Pull request and CI
  updates, Delivery (Sound, In-app banners), quiet hours, projects, history (tap opens the thread),
  unmute threads.

## Files

- `apple/Packages/FondationKit/Sources/FondationKit/NoticeModel.swift`: categories, settings, draft,
  record, preferences, context, policy, engine.
- `apple/Packages/FondationKit/Sources/FondationKit/NoticeSources.swift`: thread and PR watchers.
- `apple/Packages/FondationKit/Sources/FondationKit/NoticeCenter.swift`: observable center, storage,
  `SystemNoticeDeliverer` (UNUserNotificationCenter, Dock or icon badge, sound, haptic).
- `apple/Packages/FondationKit/Sources/FondationKit/NoticePresence.swift`: daemon presence sync.
- `apple/Packages/FondationKit/Sources/FondationKit/NoticeViews.swift`: banner, host, stack limit,
  history list.
- `crates/fondation-remote/src/notice_presence.rs`: presence and read marks.
- Mac: `ThreadNotifier.swift` (routing), `SettingsNotifications.swift`, `ShellViews.swift`
  (stack limit), `Toasts.swift` (dedupe, fallback host).
- iOS: `MobileSettingsNotifications.swift` (MSNotifier routing), `MobileNoticeCenter.swift`
  (adapter, pill), `MobileShell.swift` (banner host above the composer).

## Known limits

- An iPhone that stays suspended keeps its delivered notifications until it runs again (reads on
  another device are not pushed); the background refresh clears them when iOS grants it.
- The Mac has no machine health source yet (the iOS pill reads the daemon's host pressure).
- Toasts other than duplicates are not routed through NoticeCenter (they are action feedback).
