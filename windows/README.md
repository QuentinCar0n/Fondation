# Fondation for Windows

A WinUI 3 app in C# (.NET 9) on the shared Rust core. It runs unpackaged and self-contained: a folder
to copy, with nothing to install.

| Project | What it is |
| --- | --- |
| `Fondation.Core` | The C# bindings of `crates/fondation-client-core` (generated, not in git) and its dll. |
| `Fondation.App.ViewModels` | Everything that is not drawing: the core behind `ICoreClient`, the daemon supervisor, the shell, the settings, the colors that are computed. No WinUI. |
| `Fondation.App` | The windows, pages, controls and tokens. |
| `Fondation.Core.Tests`, `Fondation.App.Tests` | xUnit, no desktop needed. |
| `Fondation.App.UiTests` | xUnit with UI Automation (FlaUI) on the built app. Needs a desktop, see below. |

Package versions are in `Directory.Packages.props`, for all projects.

## Build

```powershell
scripts\windows\build-app.ps1            # -Clean, -Configuration Release, -SkipTests
windows\artifacts\app\Fondation.exe
```

It builds the Rust core, `fondationd` and its launcher, the bindings, the solution, runs the tests, and
puts the app with its daemon in `windows\artifacts\app`. Needs the Rust toolchain and the .NET 9 SDK.

`Fondation.sln` opens in Visual Studio once the script ran (the bindings must exist).

## How it is put together

- `App.xaml.cs` makes the services and the main window. One app per account: a second start, a task of
  the jump list or a `fondation://` link goes to the first.
- `AppModel` (view models) is the app without its views: core, settings, keys, commands, shell, toasts,
  palette, banners. `AppServices` adds the theme, the registry and the windows. Every view gets it.
- `MainWindow` holds what is of the window. `Shell/` holds the frame: sidebar, content, right panel,
  what is open above, settings sheet, palette. None of them knows an area.
- `Areas/` has one file per area of the parity lists. It fills the registry; see below.
- Closing the window hides it: the icon beside the clock opens it again. Ctrl+Q twice, or held, ends the app.

### The daemon

`DaemonSupervisor` follows `DaemonLauncher.swift`: it adopts the daemon that owns the data folder, else
starts the logon task when this account has it (`docs/windows-daemon.md`), else starts
`fondationd-launcher.exe` beside the app, and ends it when the app quits. The token of `api-token` goes
only to a daemon proven to be the one of that folder (its lock is held, and it answers with the identity
kept there). No pairing.

| Variable | Use |
| --- | --- |
| `FONDATION_DEV_DAEMON` | The `fondationd.exe` to start. |
| `FONDATION_DAEMON_DATA_DIR` | Another data folder. The logon task is then ignored. |
| `FONDATION_DAEMON_URL` | A daemon already running. Its token: `FONDATION_DAEMON_TOKEN_FILE`, or the `api-token` of `FONDATION_DAEMON_DATA_DIR`. |
| `FONDATION_APP_DIR` | Another folder for the app's own files (default `%LOCALAPPDATA%\Fondation\app`: settings, cache, `app.log`). |

## Build an area

Write in the file of your area (`Fondation.App/Areas/XArea.cs`), in a folder of your own in `Fondation.App`
and in `Fondation.App.ViewModels`, and under your marker in `Strings/Texts.resx`. `AreaList.cs` already names
every area, and what is not built has a placeholder: registering the same id again replaces it. Do not edit
`Shell/`, `MainWindow` or the registry.

```csharp
public static void Register(AppRegistry app)
{
    // A page in place of the conversation. Open it: services.Shell.ShowPage("health"); Back closes it.
    app.Page(new(PageIds.Health, Texts.Palette_Health, (s, argument) => new HealthPage(s)));

    // A command. A menu item, a key, the palette and the tray run it by its id; false: not for me now.
    app.Services.Commands.Handle("chat.find", () => { find.Open(); return true; }, () => app.Services.Shell.HasThread);
    // A variable of the when clauses: needed for terminalFocus, previewFocus, composerEmpty, modelPickerOpen.
    app.Services.Commands.Flag("terminalFocus", () => terminal.HasFocus);
    // A menu of its own, after Chat.
    app.Menu(new("bots", "Bots", [new("New Bot…", "newBot")]));

    // A section of the sidebar. The threads are at 100: this one is above them.
    app.Fill(Slot.SidebarList, 50, s => new BotsSection(s));

    // The row of an item type. ITimelineRow.Update brings the new text while it streams.
    app.TimelineRow("assistant_message", c => new MarkdownRow(c));

    // A place of the thread page or of the composer: Slot lists them all, with what is there already.
    app.Fill(Slot.Composer, 0, s => new ComposerView(s));
    app.Fill(Slot.ComposerEnd, 0, s => new DictationButton(s));

    // A surface of the right panel; its letter opens it from the list of surfaces.
    app.Surface(new("files", "Files", AppIcon.Files, 'F', s => new FilesSurface(s)));

    // The content of a group of the settings, by its slug in SettingsMap (view models).
    app.SettingsPage("voice", s => new VoicePage(s));

    // Something over the window: services.Shell.Overlays.Show("snooze", argument). Escape and the veil close it.
    app.Overlay(new("snooze", OverlayFrame.Dialog, (s, argument) => new SnoozeDialog(s, (string)argument!)));

    // The palette, and the menu of the tray icon.
    app.Services.Palette.More.Add(() => [new("Bots", entries)]);
    app.Services.TrayItems.Add(() => [new("Stop all bots", "bots.stopAll")]);
}
```

What each needs from the model:

| Need | Where |
| --- | --- |
| A route of the daemon | `services.Core.GetAsync / PostAsync / DispatchAsync / GetKvAsync` (`CoreCalls`), or a call of `ICoreClient` |
| A rule, a text or a figure of the Apple apps | `Rust.X(...)`: the functions of `logic/` in the core. Never a second one in C# |
| All fields of a thread | `ThreadInfo.Full`, `services.Facts.Thread(id)` |
| A setting of this device | `services.Prefs` with the Mac's key. The core's registry must have it, a test checks |
| A setting of the daemon | `services.Daemon` (`/api/settings`) |
| A toast | `services.Toasts.Show(ToastKind.Error, title, detail)` |
| The key of a command in a tooltip | `services.Keys.WithHint(text, "chat.new")` |

Default keys are in the core, `logic/keybindings/catalog.rs`. A command with a key in that table only needs a handler.

### The conversation

`Conversation/` and `Markdown/` (both projects) hold the thread. The core makes the rows (`TimelineModel`);
`ThreadPageViewModel` feeds it off the UI thread, 25 times a second at most, and changes only the rows that
changed. `services.Conversation` (`ConversationModel`) is the door of the other areas:

| Need | Where |
| --- | --- |
| Draw an item type | `app.TimelineRow("approval_request", c => new ApprovalCard(c))`: the names are in `ItemTypes.Of`. `c.Item.Card` is what the core made of it, `c.Item.Details` its fields (requests and plans), `c.Page.Model.ItemJson(id)` the whole. Hide every button when `c.ReadOnly`. Implement `ITimelineRow` to keep a view when its item changes |
| Something above the composer | `Slot.AboveComposer`; the goal, the missing folder and the selection bar are there already |
| Go to a message | `Page.JumpAsync(itemId, top, smooth, ordinal)`: with the ordinal, one far above is loaded first |
| A message left the composer | `Conversation.Sent(threadId)`: the view goes to the end and follows |
| Quote, cite, edit from here, add to chat | the composer sets `Conversation.Composer` (`IComposerDoor`); without it these actions do not show |
| A thread, a file, a link | `Conversation.OpenThread(id, main)`, `OpenFile`, `OpenDiff`, `OpenInBrowser` |
| "Run in terminal", the browser, a pull request | set `Conversation.Terminal`, `BrowserAsked`, `PullRequestAsked` |
| Room for the details card | set `Conversation.DetailsShown` |
| Save a plan | `SavePlanDialog.ShowAsync` |
| A text of the assistant | `new MarkdownView(new MarkdownContext(services, threadId, itemId), size).Set(text, streaming)` |
| What a file holds | `DocumentPreview.Of(kind, bytes, services)`, `new PdfView(bytes)`, `new HexView(bytes)`; the kind is `Rust.FilePreviewer` of the core |
| The panel of an extension | `new ExtensionView(services, extensionId, contributionId)` |

Two rules learned here. A timer is made with `Motion.Every` or `Motion.Loop`: one that is kept with its element is
never freed, nor is the element. A named group that a test or a screen reader must find derives from `GroupView`: a plain
`UserControl` is not in the tree of UI Automation.

### Requests, notices and the panel

`Approvals/`, `Notices/` and `Surfaces/` (both projects) hold the requests of an agent, what the app tells, and the
right panel.

| Need | Where |
| --- | --- |
| A card that asks | `new ApprovalCard(new ApprovalAsk(Rust.ApprovalSummary(...)), (verb, note) => ...)`: threads, sub-agents, bots and extensions use the same |
| Something that needs the person | `services.Notices.Requests.Post(notice, answer)`: the bell, the banner of the window, Windows. The devices of the account: `Requests.TakeDevices` |
| A line in the history | it comes from the threads and the pull requests by itself (`NoticesModel`) |
| The tab of a surface | `SurfaceSpec.TabTitle`, `TabMenu` for lines of its own in its menu, `NameKey` when a person can rename it. `Registry.RefreshTabs()` when the title changes |
| Why a surface cannot open now, its place in the list | `SurfaceOffer` |
| Its key | Alt and its letter, by itself; Terminal has Ctrl+J, since Alt+T is the theme |
| Git, pull requests, issues, automations of the project | `services.Project` (`ProjectFacts`) |
| A row of the card "Thread details" | `Slot.DetailsGit`, `Slot.DetailsUsage` |
| "Mute tab" of the preview | `services.Offer.BrowserMuted` |

Two traps. A number given to the constructor of an object of the core (`new LongPoll(3_000)`) is taken for a pointer: give
it a variable of the right type (`ulong`). A class made from `SoftButton` cannot take its style: keep the button as a part.

In a debug build, `FONDATION_TIMELINE_PERF=<thread id>` loads that thread whole when it opens, scrolls it, writes a long
reply at its end, and puts the figures in `app.log`; `FONDATION_PREVIEW_FOLDER=<folder>` puts the previews of its files
in place of the gallery.

### Git, pull requests and issues

- `AppServices.Git` (`GitServices`) holds the models: `Repo` (state and actions of the repository of the open
  thread), `Diff`, `Linked`, `Forge` (lists, details and actions of GitHub, with their caches) and `Pulls`.
- `ForgeRoute.Take(services, url)` opens the address of a pull request in the app or in the browser, as the setting says.
- A page with a header of its own in the row of the title implements `IPageHeader`.
- A page is made of `Part`s: each is made again only when what it shows changed, never while a menu is open over it
  (`IFlyoutHold`), and it keeps the keyboard where it was.
- `core.RunAsync(plan)` gives a call the time its plan asks for. A plain `RequestAsync` ends after 15 s.
- The map of the linked machines (`LinkMapPage`) stands on the page Computers of the settings, by `EnvironmentsPage.Map`.
- UI tests have no GitHub: `FakeGh` puts a `gh.exe` in the account of the test that answers from a JSON file and
  notes each call. `FakeGh.Set("fail", ...)` makes a command fail.

### Automations, workflows, the browser and the devices

- `services.Automations`, `services.Workflows`: the lists, one page and the queue of the automations, the runs and the
  files of the workflows. `ListWatch.FollowAsync` follows a list that the daemon answers when it changes.
- The browser has two sides. `BrowserModel` drives the web view of this PC behind `IBrowserPage` (`WebPage`), one
  data folder for each profile (`BrowserProfiles`). `services.ServerBrowser` follows the tabs that agents drive in the
  machine's browser, which show first. `Show(tabId)` opens the panel on one.
- `services.Devices` holds the panel of the devices (`DevicePanel` of the core). fondationd on Windows has no device
  routes: it does not announce `simulators`, and the panel and the settings say so. Sentences of the core about
  simulators go through `DevicesModel.Words`.
- `Announce` of `services.Notices` tells something that is not in the history of a thread, with what a click does.
- UI tests: `Steps` has what several tests do, `FakeDevices` stands before the real daemon and answers its device
  routes, `Seed.Database` makes an SQLite file. A web view leaves its content in the tree of UI Automation, so a
  test finds a link of the page by its name.
- A web view is closed when it leaves the window and is made anew when it comes back.

### The settings

`SettingsPages/` holds the pages, `Settings/` of the view models what they keep. A page is made again each time it opens.

| Need | Where |
| --- | --- |
| A row bound to a preference | `new Rows(services)`: `rows.Switch(key, title, detail)`, `rows.Pick(key, title, detail, options)`, `rows.Numbers`, `rows.Slider`. A reset text shows the arrow while the value is not the usual one |
| A row bound to the daemon | `rows.Switch(rows.Daemon("field", true), ...)` |
| A value a project may replace | `new ScopedValue(services, "name", "true")` with `rows.Machine(value)` and, after the title, `new InheritanceMark(services, value)` |
| The project of the page | `services.Scope`, one for the whole sheet. `rows.ScopeBar(slug)` first in the page, and `rows.Scoped(make)` around it |
| Rows of the simple or the advanced interface | `rows.Advanced`. A row that depends on another: `Rows.When(row, source, shown)` |
| Values of `/api/kv` | `services.Data`: a copy on this device, sent again until the machine answers. Not for a value with a token: read it with `Core.GetKvAsync` |
| A sheet over the settings | `Sheets.Show(services, close => Sheets.Frame(width, title, sentence, content, buttons))` |
| A model of a provider | `ModelMenu.Make(services, source, label)` |
| A token the user types | `CredentialVault` (Credential Manager) |
| A program of the terminal | `ConsoleProgram.Run` for its answer, `ConsoleProgram.Show` in a window the user sees |
| What an organization forbids | `services.Policy`, `new PolicyNote(services, capability)` |

Places for other areas: `AboutPage.More` (what is new, updates), `EnvironmentsPage.Map` (the map of the links), and the
controls `DeviceHostsSection`, `SshSourceCheck`, `RemoteDeviceList` (Devices), `SecretSource` (variables of a provider).
`fondation://settings/<slug>` opens a page. A page that throws while it is made shows an error in its place and writes
`settings page <slug>` in `app.log`, which the UI tests look for.

### Views

- Views are made in code with the shared controls of `Controls/`: `Kit` (texts, lines, columns, names),
  `SoftButton`, `Blocks`, `SettingsKit`, `Fields`, `Activity`, `Data`, `Marks`, `ThemeCards`. Look at them all with
  Ctrl+Shift+F12 in a debug build (`Pages/GalleryPage.cs`); a new shared control gets a line there.
- Colors come from `Tokens.Brush("Fg")`, or `{ThemeResource FgBrush}` in XAML. A brush follows the theme, the
  accent, the mode and the contrast themes by itself. A new token is a line of `TokenTable.cs`, then the tests
  with `FONDATION_UPDATE_TOKENS=1`, which write `Tokens.xaml`.
- Icons are named by role: `AppIcon`. `SfSymbols.Of` takes the name of an SF Symbol that comes as data.
- Movements go through `Motion`, which stands still when animations are off in Windows.
- Every control has a name (`.Named(name, id)`), with the ids of the Mac (`fd.sidebar.search`). A text is
  `Texts.Area_Key`; `Texts.X.Fill(("name", value))` puts the values in.
- What can be clicked in the top 52 pixels: implement `ITitleBarContent`, or the title bar takes the click.
- A view that listens to something longer lived than itself uses `.While(subscribe, unsubscribe)`.

## UI tests in a real session

WinUI does not draw in session 0, where services, SSH and agents run. Two scripts give it a desktop:

```powershell
scripts\windows\build-app.ps1
scripts\windows\ui-test.ps1 -Out C:\temp\shots         # all UI tests; -Filter Name for some, -Build to build first
scripts\windows\ui-session.ps1 -Command 'Start-Process notepad; Start-Sleep 5' -Out C:\temp\shots   # any command
```

Run them as an administrator or SYSTEM, with nobody signed in on the PC (they refuse otherwise: Windows 11
has one interactive session, and they never take the one of a person). No restart.

What `ui-session.ps1` does, in about 30 s besides the command: it makes a standard user `fdui-<id>` with
a random password, turns the automatic sign-in on for it and ends the console session, which shows the
sign-in screen only; Windows signs the user in; the automatic sign-in is off again at once. The command
runs in that session, then the user is signed out and removed with its profile.

- **Nothing is kept**: no test user, no password file, no automatic sign-in. The password is in the memory
  of the script and, until the desktop is there (a few seconds), in the LSA secret of the automatic
  sign-in, readable by SYSTEM and administrators only. A run that is killed leaves the user behind: the
  next run removes it first.
- `-Copy` puts files in the run folder, where the command starts. `FONDATION_UI_SHOTS` names the folder
  whose PNG files come back. `output.txt`, `exit.txt` and a last picture of the desktop come back too, and
  `-ShotEvery 5` adds one every 5 seconds. The exit code of the script is the one of the command.
- The account is new: its first logon opens the Start menu and the programs that start with every
  account. The script closes both, in that session only.

To add a UI test: a `[UiFact]` in `Fondation.App.UiTests`, with `AppDriver`; start it with `AppDriver.StartFresh()`,
which only runs in the account of the harness. `AppDriver.Shot("name",
window)` takes a picture, and a failed test leaves `failure.png`. Two things to know: `Click` goes through UI
Automation, so use `MouseClick` where the mouse itself matters (title bar), and `Drag` for a drag, since WinUI
does not see a cursor that is only placed.
