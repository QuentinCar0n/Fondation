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

- `App.xaml.cs` makes the services (`AppServices`) and the main window. One app per account: a second
  start shows the window of the first.
- `MainWindow` holds what is of the window: place, title bar, columns, shortcuts. The three columns are
  `SidebarView`, `ContentView` and `RightPanelView` in `Shell/`.
- `ShellViewModel` is what the window shows; `SidebarViewModel` makes the rows of the list from the
  core's shell snapshot and changes them in place.
- `AppSession` keeps the core attached to the daemon of this PC, with `DaemonSupervisor`.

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

### Add a page

- In the content area: a value in `MainPage` (`ShellViewModel.cs`), a view in `Pages/`, a line in
  `MainPages` (`Navigation/Registry.cs`). Open it with `Shell.Go(new Place(MainPage.X))`: back and
  forward follow.
- In the settings: a view in `SettingsPages/` made of `SettingsRow`, a line in `SettingsPageList`.
- In the right panel: a view in `Pages/`, a line in `PanelSurfaces`.

What a page shows and does goes in `Fondation.App.ViewModels`, with a test. A call of the core that is
missing is added to `ICoreClient`, `CoreClient` and the `FakeCore` of the tests.

Rules of the views:

- Colors come from `Theme/Tokens.xaml` with `{ThemeResource XBrush}`, never a value in a page.
  `TokensTests` compares that file with the Swift sources: a new token is copied from there, for dark
  (`Default`), `Light` and `HighContrast`.
- Icons come from `RoleIcon` by role (`Role="Search"`). A new role is a value of `AppIcon` and its
  symbol in the same file.
- Every control a test or a screen reader needs has an `AutomationProperties.AutomationId`, with the
  names of the Mac (`fd.sidebar.search`, `fd.thread.title`...) and a `Name`. A thread row has the id of
  its thread, a folder the one of its project.
- A button in the top 52 pixels must be in `TitleBarControls` of its view, or the title bar takes its clicks.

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

To add a UI test: a `[UiFact]` in `Fondation.App.UiTests`, with `AppDriver`. `AppDriver.Shot("name",
window)` takes a picture, and a failed test leaves `failure.png`. Two things to know: `Click` goes through UI
Automation, so use `MouseClick` where the mouse itself matters (title bar), and `Drag` for a drag, since WinUI
does not see a cursor that is only placed.
