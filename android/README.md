# Fondation for Android

Kotlin, Compose, Material 3 controls with the Fondation tokens. The rules (themes, ordering, links, launch, figures) are in the Rust core, `crates/fondation-client-core`, and reach Kotlin through the generated bindings of `:core-bindings`. Never write a second version of a rule here.

## Build and test

```sh
scripts/client-core/build-android.sh           # bindings, Android libraries, host library
cd android
./gradlew :app:testDebugUnitTest               # JVM tests, with the real core
./gradlew :app:assembleDebug :app:assembleDebugAndroidTest
../scripts/android/shots.sh ~/shots            # tests on the emulator, phone then tablet, and their pictures
../scripts/android/e2e.sh                      # pairing, a turn and an approval against a real fondationd
adb shell am start -n app.fondation.android/.gallery.GalleryActivity   # every shared component
```

`shots.sh <folder> <class or class#method>` runs your own tests. It takes `~/sdd/emulator.lock`: one agent at a time.

## Where things are

| Folder | What |
|---|---|
| `data/` | the core client, the repository, the settings of the phone (`SettingsStore`) |
| `ui/theme/` | tokens: `Fondation.colors`, `Fondation.data`, `Type`, `DataType`, `Radii`, `Shapes`, `Dimens`, `LocalMotion`, haptics |
| `ui/symbols/` | `Sym`, generated from `tools/symbols.tsv` |
| `ui/components/` | buttons, chips, rows, sheets, banners, toasts, states, brand, indicators |
| `ui/data/` | cards and charts of the data pages |
| `ui/shell/` | routes, navigation state, phone and tablet frames, links, launch |
| `ui/registry/` | what an area can add to the app |
| `ui/<area>/` | one package per area, each with its `<Area>Area.kt` |

An area writes in its own package and in its own `res/values/strings_<area>.xml`. It does not edit `ui/shell`, `ui/registry` or `Areas.kt`: everything it needs is registered from its `<Area>Area.kt`.

## Add a screen

Every screen of the parity lists already has its route in `ui/shell/Route.kt` and a placeholder in its area. Replace the placeholder:

```kotlin
val TerminalArea = Area("terminal") {
    screen<Route.Terminal> { route ->
        val vm = areaViewModel { graph -> TerminalViewModel(graph.repository, route.threadId) }
        TerminalScreen(vm, navigator)
    }
}
```

- `navigator` moves the user from this screen: `open(route)`, `back()`, `replace(route)`, `openThread(id)`. A route that is a sheet or a cover (`Route.presentation`) opens as one, from anywhere, and its pages stack inside it. In a list with a detail, use `openDetail(route)`: it fills the detail column of a tablet and pushes on a phone.
- `navigator.shell` is the `ShellModel`, for what concerns the whole app: `compose()`, `openSettings("Appearance")`, `showPullRequest(...)`, `startThread(project, thread, text)`.
- A page is a `FondationPage`: header, fade under it, insets, keyboard, and an optional `bottom` that floats over the end. Give its padding to the content of the scroll view.
- `LocalTablet.current` is true on tablets and unfolded foldables. `LocalSelectedDetail.current` is the page open beside a list.
- The lists of the PR / Issues tab and the Settings home read `LocalPageSearch.current` (query and padding).
- Routes hold ids, never content: they are saved when the system ends the app.

## The thread

`ThreadViewModel` holds the thread; `ThreadFeed` (`ui/thread/feed/`) makes its list. The core groups and words the items (`TimelineModel`, fed by `feedTimeline`), the feed reads the Markdown, all of it off the main thread, 25 times a second at most. A long reply is cut in pieces of 8 blocks, so that the list draws what is on screen only, and a reply being written changes its last piece only. A long thread shows its last 40 rows first, the older ones join in the next moments. `FeedScroll` (`ui/thread/list/`) keeps the reader's place: at the end the list follows, anywhere else nothing moves.

| Folder | What is in it |
|---|---|
| `ui/thread/feed/` | the list, the options, the accounts and skills of the machine |
| `ui/thread/list/` | the `LazyColumn`, the place of the reader and its memory |
| `ui/thread/rows/` | one row per type of item |
| `ui/thread/status/` | days, working row, stop, setup of the worktree, skeleton, archived bar |
| `ui/message/` | content of a message: `MarkdownText(text)` for any screen, `LocalMessageHost` for its links and files |

## Add a row to the timeline

A row receives an entry of the core (`TimelineEntry`: ids, times, and a `TimelineCard` with its texts ready) and the actions it may ask for. The rows of the thread area are at 500: an area that draws one better registers below.

```kotlin
timelineRow("approval-card", order = 100, matches = { it is TimelineCard.Request && it.kind == TimelineRequestKind.APPROVAL }) { entry, actions ->
    val card = rememberFromItem(entry, actions) { approvalCard(it, false, true) } ?: return@timelineRow
    ...
}
```

- `rememberFromItem` gives the raw item to a function of the core, off the main thread.
- Read `actions.canAct`, `running`, `answering`, `reading`, `skills` in the row: they are observed. Do not read `ThreadScope.state` in a row, it changes with each letter of the draft.
- An answer goes through `actions.approve`, `answer` or `answerRequest(RequestAction)`, which gives the text to show when the machine refuses.
- A row that draws nothing takes no space.
- `timelineAgents` draws consecutive sub-agents as one block, `timelineFoldChip` the "N agents" chip at the end of a fold, `timelineMark` a line after an item (`feed.setMarks`, "thread moved"), and the mark `handoff-pending` the divider of the next account (`feed.setHandoffPending`).

## Write in a message from elsewhere

An unsent message is a `MessageDraft`, kept by `graph.drafts` for each place. It outlives its screen and the app.

```kotlin
val draft = graph.drafts.of(DraftKey(threadId))          // or DraftKey(null, projectId) for a new chat
draft.append("src/main.rs:12 looks wrong")               // on a line of its own; nothing is sent
draft.contexts.add(newComposerContext("terminal").copy(terminalLabel = "build", text = output))
draft.files.take { graph.drafts.intake.documents(uris) } // reads, converts, checks the limits, uploads
draft.ask(ComposerAction.Send)                           // taken by the composer, now or when it shows
```

`ComposerBox` draws it, for a thread and for a new chat. A message leaves through `graph.outbox`: it is on the disk first, and a lost answer never sends it twice.

The answers to the cards of an agent go through `actions.requests` (`ThreadRequests`), with the verbs of the core only.

## Fill a slot of the thread screen

```kotlin
threadSlot(ThreadSlot.AboveComposer, "queue", order = 20) {
    // this: ThreadScope: threadId, state, navigator, graph, actions, panel
    QueuedMessages(threadId, onOpen = { navigator.open(Route.QueuedMessages(threadId)) })
}
```

Slots: `UnderHeader`, `TimelineEnd`, `AboveComposer`, `ComposerTop`, `ComposerLeading`, `ComposerTrailing`. A sheet of the thread is a route (`Route.Goal`, `Route.AttachmentTray`...), opened with `navigator.open`.

The "..." menu of the thread takes entries by section (`Top`, `Panels`, `Git`, `Bottom`). On a tablet the `Git` section is the Git button.

```kotlin
threadMenu(ThreadMenuSection.Bottom, "archive", order = 20) {
    listOf(ThreadMenuEntry(stringResource(R.string.archive), Sym.Archive) { archive(threadId) })
}
```

`AboveComposer` has fixed orders, listed in `ThreadSlot`: 300 is the state of the thread, 1300 the error. `TimelineTop`, `TimelineGuest`, `TimelineBackground` and `TimelineEnd` are rows of the list. `composerBar(id, order, applies)` takes the place of the composer (sub-agent, moved thread, room); the archived bar is at 400.

A menu entry can hold `choices` (a second page of the menu) and `checked`. `WorkPanelState.pendingFile` is the path a link asked for: the Files or the Changes surface takes it when it shows.

## Add a settings page

```kotlin
settingsPage(
    SettingsPageSpec("Notifications", R.string.title_notifications, Sym.Notifications, SettingsGroup.App, order = 10) {
        NotificationSettings(areaViewModel { NotificationSettingsViewModel(it.repository) }, navigator)
    },
)
```

The id is the name the links, the palette and the search of the core use. Without a group the page has no row in the Settings home: open it with `navigator.open(Route.SettingsPage("Voice"))`. Rows: `RowGroup`, `ListRow`, `ToggleRow`, `ChoiceRow`. Values: `rememberSetting { bool(KEY) }` follows a value, `LocalSettings.current.set(KEY, value)` saves it, and a key the core does not know is refused.

## Add a surface to the work panel

```kotlin
panel(PanelSurface.Files) {
    // this: PanelScope: thread, close()
    Header(actions = listOf(PanelAction("search", Sym.Search, "Search files") { searching = true }), subtitle = project)
    FilesScreen(thread.threadId)
}
```

The panel draws its own header: hand it your actions rather than drawing a second row. It is a column at the right on a tablet and covers a phone. `thread.panel.open(PanelSurface.Files)` opens it from anywhere in the thread.

## Draw over the whole app

```kotlin
overlay("dictation", order = 10) { DictationPill(graph) }
```

Overlays are under the sheets. Toasts are above everything: `LocalToasts.current.success("Saved")`, `.info`, `.failure(title, message, ToastAction("Try again") { })`. `rememberCopy()` copies and says so.

## Symbols

Add a line to `tools/symbols.tsv` (role, Material Symbol, filled, SF Symbol of the Apple app) and run `tools/symbols.py`. Screens name a role, `Sym.Archive`, never a drawing.

## Tests

- JVM: the view model with `FakeCoreClient` (`src/sharedTest`) and `testSettings()`, the real settings of the core in a folder of their own.
- Device: `ShellHost(extra = listOf(area)) { ... }.show(compose)` runs the real shell over the fake core with `SampleData`. `Shots.screen("name-dark")` takes a picture; the name gets `phone-` or `tablet-` in front.
- `AreaRegistryTest` checks that every route has a screen and that nothing is registered twice.

- `scripts/android/speed.sh <file>` measures the thread of 5000 items on a release build. A debuggable app runs in the slow interpreter: its figures mean nothing.
- `SampleThreads` has a thread with each kind of item; `FakeThread` plays the machine (`put`, `append`, `loadEarlier`).

## Decisions

- **Navigation state is ours.** `ShellState` is one serializable value for the phone and the tablet, so folding a device or resizing its window keeps the thread, the stacks and the sheets. Navigation 3 draws the stacks (predictive back, one view model store and saved state per page).
- **Tablet** means a window of 600 dp by 480 dp or more, not a device: a phone on its side keeps the phone layout, a narrow split window of a tablet gets it.
- **Dark by default**, whatever the system says, as on the iPhone.
- **Glass** is a tonal surface with a hairline (`Modifier.glass`). Android blurs what is behind a window, not what is behind a view, so there is no blur inside the app.
- **Rounded** design: Android has no rounded system family. The setting exists in the core, and the text stays in the system font. "Menlo" is the monospace of the system.
- **Accent buttons** have a white label in both appearances, as in the Apple code, even where the ink reads better. `readable = true` picks the readable one, as the Apple approval buttons do.
- **A pairing link** opens the pairing screen with its field filled. It never pairs by itself: any app or page can open such a link.
