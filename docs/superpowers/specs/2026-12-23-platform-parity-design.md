# Android and Windows: 1:1 parity with the Apple apps

Date: 2026-12-23. Request of the owner: "Finish 1-1 with macOS and iOS as source".
Parent spec: `2026-12-20-android-windows-core-design.md`. This spec replaces its waves 2 and 3 and details sub-project 4.

## 1. Goal

- The Android app does what the iPhone and iPad app does. Source: `apple/Apps/FondationMobile`.
- The Windows app does what the Mac app does. Source: `apple/Apps/FondationMac`.
- Shared source of both: `apple/Packages/FondationKit`.
- The source is the Swift code at the base commit of `feat/platforms`. Later changes on Apple are a new list, not a moving target.

## 2. What 1:1 means

Same: screens, navigation, order and grouping of elements, English texts word for word, states (loading, empty, error, offline), settings and their default values, colors, spacing, radii and type scale of the Fondation design tokens, behavior, daemon routes and stored keys.

Different on purpose:
| Apple | Android | Windows |
|---|---|---|
| Liquid Glass | tonal surface, blur where API 31+ gives it | Mica and Acrylic |
| System controls | Material 3 controls with Fondation tokens | WinUI 3 controls with Fondation tokens |
| SF Symbols, SF Pro (Apple license: Apple platforms only) | Material Symbols, system font | Fluent System Icons, Segoe UI Variable |
| Cmd shortcuts | hardware keyboard: Ctrl | Ctrl |
| APNs, Live Activities, WidgetKit | FCM, Live Updates, Glance | toast notifications, tray icon |
| HealthKit | Health Connect | same as the Mac page, data from the daemon |
| Speech | SpeechRecognizer on the device, and the daemon's voices | Windows speech, and the daemon's voices |
| Keychain | Keystore | Credential Locker |
| launchd helper | none | the logon task of `fondationd service install` |
| Sparkle or the Mac updater | store or signed APK | signed package feed |

A feature that cannot exist on a platform (iMessage, iOS simulators, Shortcuts) is shown as the Apple code shows an unavailable feature, or left out. Each one is a line of the parity list with the reason. Nothing is dropped in silence.

## 3. Shared logic goes in the core

`crates/fondation-client-core` gets, before the screens:
1. A generic authenticated call: `request(method, path, query, body_json) -> { status, body_json }` and its byte variant for uploads, downloads and images, on both transports (direct and Connect relay). Same errors as the typed calls.
2. A generic subscription to every daemon stream event the Apple apps use, as typed events where the screens share logic and as JSON elsewhere.
3. The logic of FondationKit that is not UI (grouping of the timeline, parsing of markdown and diffs, list ordering, settings keys and defaults, search, model catalog, usage figures). It is ported once in Rust with the Swift tests translated, never once per app.

UI code holds no business rule that the core can hold.

## 4. Parity list

`docs/parity/mobile.md`, `docs/parity/mac.md`, `docs/parity/core.md`: one line per screen, element group and behavior, with an ID, the source file and line, the exact texts, the route or key, and the state on the target platform: `todo`, `done`, `n/a: reason`. A line is `done` only with a named test or a screenshot. The work is finished when no line is `todo`.

## 5. Verification

- Core: Rust tests against a real `fondationd`.
- Android: JVM tests, Compose tests on the emulator of `fondev-linux`, screenshots of every screen in light and dark, phone and tablet.
- Windows: xUnit tests of the view models, UI Automation tests in a real user session on `fondev-win`, screenshots of every page in light and dark.
- Each screenshot is compared with the Swift source of the screen by a reviewer that did not write it.

## 6. Branches

Integration branch `feat/platforms`, from `origin/main`, holding `feat/client-core`, `feat/windows-daemon` and `feat/android-app`. Work goes there. No pull request and no merge into `main` without the owner. Nothing under `apple/` changes.

## 7. Needs the owner

Firebase project (push on Android), signing certificate (Windows), Play Store account. The work goes on without them: the code is written and tested with fakes, and the item stays open in the list.
