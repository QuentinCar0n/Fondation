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
