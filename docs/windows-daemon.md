# fondationd on Windows

`fondationd` runs natively on Windows x86_64. It starts at your logon through a scheduled task,
runs Claude Code (or another agent) for your clients, and updates itself from the signed release
manifest.

## What is installed, and where

| What | Where |
| --- | --- |
| Programs | `fondationd.exe` and `fondationd-launcher.exe`, from `fondationd-x86_64-pc-windows-msvc.zip`, in the folder you unpack them to (for example `%LOCALAPPDATA%\Fondation\bin`). Keep both in the same folder: the logon task runs the launcher, which starts the daemon next to it. |
| Data | `%LOCALAPPDATA%\Fondation\data`, or the folder given with `--data-dir`. A folder the daemon makes is yours alone. The API token and the keys are readable by your account only, in any folder; see [Your own data folder](#your-own-data-folder) for one that exists already. |
| Your folders | `%USERPROFILE%\.fondation`, whatever the data folder: the bots' folders (`bots`), the speech models (`speech-models`) and the folder of threads without a project (`no-project`). |
| Logs | Two files in `%LOCALAPPDATA%\Fondation\logs` (with `--data-dir DIR`: `DIR\logs`). `fondationd.log` is what the daemon does. `fondationd.err.log` is why it did not start or was started again: look there first when nothing answers. Each is renamed above 10 MiB, and the three older ones are kept. |
| Logon task | `\Fondation\fondationd` in Task Scheduler, run at your logon, hidden, with your own rights (never a Windows service). |
| Update files | In the programs folder: `<name>.exe.previous` and `fondationd.exe.previous.schema` (the rollback point), `<name>.old.exe` (removed at the next start). |

Check the zip against `SHA256SUMS` of the release before you unpack it.

You also need Claude Code, installed and signed in for your account: the native installer
(`claude.exe` in `%USERPROFILE%\.local\bin`) or the npm package `@anthropic-ai/claude-code`.
Sign in once with `claude auth login`, or set `CLAUDE_CODE_OAUTH_TOKEN` in your user
environment. The daemon looks for `claude` in your `PATH`, then in the usual install folders,
and prefers a `claude.exe` to an npm `claude.cmd` wherever they are: with both installs, the
native one runs. To run another one, set its path for the Claude provider in Settings >
Providers.

## Install, status, uninstall

Run these in a terminal of your own session (not as SYSTEM or another service account, which
`service install` refuses), from the programs folder:

```powershell
.\fondationd.exe service install            # --port N, --share, --no-share, --data-dir DIR
.\fondationd.exe service status
.\fondationd.exe service uninstall
```

`service install` registers the task and starts it now; it prints the data folder, the port and
whether the daemon is shared, and says when it answers. A first install takes the default folder,
port 7433 and this PC only. Running it again replaces the task and restarts the daemon with the
options it had: a port, a data folder or `--share` you do not give again is kept. `--share` makes
the daemon listen on every network interface instead of this PC only, so other devices of your
network (or your Tailscale network) can reach it; they still need to be paired, or to send the API
token of the data folder. `--no-share` turns it off again.

`pair` prints the link that pairs an app with the daemon. Plain `.\fondationd.exe pair` is for an app
on this PC. For a phone or another computer, with a daemon installed with `--share`, name the address
that device reaches the PC at (`ipconfig` shows it; a Tailscale address works too):

```powershell
.\fondationd.exe pair --host <address of this PC>
```

Windows Firewall must let the daemon answer: allow `fondationd` when Windows asks, or add an inbound
rule for its port from an administrator PowerShell:

```powershell
New-NetFirewallRule -DisplayName "Fondation" -Direction Inbound -Protocol TCP -LocalPort 7433 -Action Allow
```

`service status` says whether the task is installed and running, which data folder it uses and
whether that folder is missing, and how the last run ended when it did not end well.
`service uninstall` stops the daemon and removes the task; the data and the programs stay, delete
them by hand if you want them gone.

The task of another account of the PC is never replaced nor removed. An administrator sees it: both
commands name that account and stop. Windows may hide it from a standard account: `service uninstall`
then says that nothing is installed, and `service install`, refused by Windows, that another account
may have the task. When it was a local account that is no longer on the PC, an administrator can remove
its task with `service uninstall`. Windows cannot tell a deleted account of a domain from one it cannot
reach now: that task stays, and the message gives the command that removes it.

A task changed by hand can have options that `service install` does not write (`--host`, a data folder
without its full path): it names them and stops, instead of dropping them.

The launcher makes the data folder again (empty) when it is gone, and starts the daemon in it. When it
cannot, because the drive is not connected for example, it says so in
`%LOCALAPPDATA%\Fondation\logs\fondationd.err.log` and tries again until the drive is there. It
starts the daemon again when it stops on its own: after 1 s, then up to 60 s between tries if it
keeps failing. When the task ends (or you sign out) the daemon and
everything it started stop with it.

### Your own data folder

With `--data-dir`, prefer a folder that does not exist yet: it is made private. A folder made
below `C:\` or on another drive can usually be read and changed by every account of the PC:

- when other accounts can write to it, `service install` refuses it and prints the `icacls` command
  that makes it yours alone. A daemon that finds its folder like that at its start, after an update
  for example, ends (exit code 77) and is not started again: `service status` says so, and
  `fondationd.err.log` has the command;
- when it belongs to another account, it is refused the same way: use another folder, or, if the data in
  it is yours (from an account you no longer have), run the two commands it prints (`takeown`, then
  `icacls`) as an administrator;
- on a drive formatted in FAT or exFAT, which keeps no permissions, it is refused too: use an NTFS
  drive;
- when they can only read it, `service install` prints a warning, and each start writes it to the
  log.

An `api-token` file that belongs to another account is refused too.

A folder on a network share (`\\server\share\project`) can be a project once you add it yourself.
Any other path on a share, asked by a client, a web page or an agent, or reached through a link in
a project, is refused before Windows contacts the server.

## Restart

```powershell
schtasks /End /TN "Fondation\fondationd"
schtasks /Run /TN "Fondation\fondationd"
```

Signing out and back in works too, as does `fondationd service install` again.

## Update and rollback

```powershell
.\fondationd.exe update --check     # is there a newer version? (--channel beta for prereleases)
.\fondationd.exe update             # download, check the signature and SHA-256, install
```

The update replaces both programs while they run. A running daemon keeps the old version until
it restarts (see Restart); an update started from the Fondation app restarts it by itself. The
replaced programs are kept as the rollback point, and the command says when no rollback point
could be kept.

To go back to the previous version, stop the daemon, roll back, start it again:

```powershell
schtasks /End /TN "Fondation\fondationd"
.\fondationd.exe update --rollback
schtasks /Run /TN "Fondation\fondationd"
```

If you installed the task with `--data-dir DIR`, give the rollback the same folder, else it rolls
back the database of the default folder and not yours:

```powershell
.\fondationd.exe update --rollback --data-dir DIR
```

The rollback puts back both programs and, when the newer version migrated the database, the
copy of the database taken before that migration.

## Microsoft Defender

Real-time protection scans the files the daemon writes (database, logs, attachments). Measured
on Windows 11 Pro with real-time protection on, with `scripts/windows/daemon-e2e.ps1` (release
programs, model `claude-haiku-5-5`), median of 3 runs each, on 22 December 2026, before the scenario
got its two commands that wait for an approval:

| | No exclusion | Data folder excluded |
| --- | --- | --- |
| Daemon start to first answer | 1.1 s | 1.3 s |
| First Claude turn (reply "OK"), native `claude.exe` | 1.8 s | 2.2 s |
| First Claude turn, npm package | 1.8 s | 2.0 s |
| Whole scenario (two short turns, a stopped turn, a command and a file, a restart) | 20.6 s | 23.3 s |

The exclusion gains nothing: the runs with it were not faster (a little slower, as Claude's
answer times varied between the two series), and the time goes to Claude's answers, not to the
files the daemon writes. It is not worth it: keep Defender scanning everything.

If you still add one, exclude the data folder only, from an administrator PowerShell
(`Add-MpPreference -ExclusionPath "$env:LOCALAPPDATA\Fondation\data"`; remove it with
`Remove-MpPreference` and the same path). The price: files in that folder are no longer scanned
when they are written, including the attachments clients send. Never exclude the programs
folder, your project folders, or processes (`fondationd.exe`, `claude.exe`, `node.exe`): a
process exclusion stops the scan of every file the agents read and write.

## Known limits

- One Windows account per PC can own the logon task `\Fondation\fondationd`.
- The programs have no Authenticode signature yet: SmartScreen may warn when `fondationd.exe` is
  first started. The update checks the signed manifest and the SHA-256 of the zip.
- Some features exist on a Mac only: computer control by a bot, its virtual machines, its mail,
  calendar and iMessage tools, remote desktop, the simulators, Apple Mail, dictation with a model on
  this machine, and opening or restarting the Fondation app from another device. The daemon refuses
  them on Windows, but an app may still show their entry: choosing it gives an error or an empty
  screen.
- The PC is not kept awake while an agent works: with short sleep settings, a long turn stops when
  the PC goes to sleep.
- A bot that runs on a model directly, not through Claude Code or another agent, knows the folders
  it may use, and those it may not, by their identity on the disk. A volume copied block by block
  and attached beside its source has the same identities: a folder of the copy is then taken for the
  one it copies. On a network share, an allowed folder written in another case asks for your approval.
- The host pressure notice on Windows tells a full disk only (less than 5 GB free on the volume of
  the data folder). Memory and processor pressure are not measured, and the battery, power and idle
  state of the PC read "unknown" in Diagnostics.
- Memory and processor use in Diagnostics come from Windows itself. One process cannot be
  interrupted there, only ended (Kill).
- Edge does not start under a service account (SYSTEM): previews and the agent browser need the
  daemon in your own session, as the logon task runs it.
- Tested on Windows 11 only; Windows 10 22H2 is not tested.
- ARM64 is not built.
