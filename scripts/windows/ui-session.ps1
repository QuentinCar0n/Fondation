<#
.SYNOPSIS
Runs a command in a real interactive Windows session of a throwaway standard user, and brings
back its exit code, its output and PNG screenshots.

.DESCRIPTION
WinUI (and any desktop program) does not draw in session 0, where services, SSH and CI agents run.
This script signs a throwaway user in on the console of the PC, without a restart:

1. it creates a local standard user with a random password;
2. it turns the automatic sign-in of Windows on for that user and ends the console session, where
   only the sign-in screen is: Windows makes a new one and signs the user in. The password is an
   LSA secret (readable by SYSTEM and administrators only) for those few seconds: it is deleted,
   and the automatic sign-in is off again, as soon as the desktop is there;
3. it starts the command in that session through a scheduled task with the user's interactive
   token, waits for its end, and takes screenshots of the desktop;
   The programs that Windows starts with every account are ended in that session, and the Start
   menu that opens by itself at a first logon is closed, so they do not cover what is tested;
4. it signs the user out, then removes the user, its profile, the task and the run folder, and puts
   back the registry values it changed.

Nothing is kept: no test user, no password on the disk, no autologon. When a run is killed before
step 4, the next run removes what it left (users named fdui-*, folders of %ProgramData%\FondationUi).

The command is a PowerShell command line. It runs in the run folder (writable by the user), where
the files and folders of -Copy are put first. Its environment has:
- FONDATION_UI_RUN: the run folder;
- FONDATION_UI_SHOTS: a folder; every PNG written there comes back in -Out;
- the variables of -Variables.

-Out gets: output.txt (standard output and errors), exit.txt (exit code), display.txt, the PNGs, and
desktop-end.png, the desktop at the end of the command.

Needs an administrator or SYSTEM, and nobody signed in: Windows 11 has one interactive session at a
time, and this script never takes the one of a real user. A Remote Desktop connection of this PC to
itself was tried first: on the fondev-win image its session ends after 60 s, before any desktop.
Windows PowerShell 5.1 or PowerShell 7.

.PARAMETER Command
The PowerShell command line to run, for example '.\Fondation.App.UiTests.exe --shots light'.

.PARAMETER Copy
Files or folders to put in the run folder before the command starts (a folder keeps its name).

.PARAMETER Out
Folder of the results on this side (made when missing; files of the same name are replaced).

.PARAMETER Variables
Environment variables of the command. They are written in the run folder: no secret here.

.PARAMETER ShotEvery
Takes a screenshot of the desktop every N seconds while the command runs (0: none).

.PARAMETER Width
Width of the desktop, with -Height; the nearest smaller size the display has when it lacks this one.

.EXAMPLE
scripts\windows\ui-session.ps1 -Command 'Start-Process notepad; Start-Sleep 5' -Out C:\temp\shots
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Command,
    [string[]]$Copy = @(),
    [Parameter(Mandatory)][string]$Out,
    [hashtable]$Variables = @{},
    [int]$ShotEvery = 0,
    [int]$Width = 1600,
    [int]$Height = 900,
    [int]$TimeoutSec = 600
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 2

$prefix = 'fdui-'
$base = Join-Path $env:ProgramData 'FondationUi'
$policyFile = Join-Path $base 'policies.json'
$autologonFile = Join-Path $base 'autologon.json'
$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$user = "$prefix$id"
$run = Join-Path $base $id
$task = "FondationUi-$id"
# No privacy questions and no "Hi" animation at the first logon of the user.
$policies = @(
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE'; Name = 'DisablePrivacyExperience'; Value = 1 },
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'; Name = 'EnableFirstLogonAnimation'; Value = 0 }
)
$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
# The automatic sign-in of $user, on until its desktop is there.
$autologon = @(
    @{ Path = $winlogon; Name = 'AutoAdminLogon'; Value = '1' },
    @{ Path = $winlogon; Name = 'DefaultUserName'; Value = $user },
    @{ Path = $winlogon; Name = 'DefaultDomainName'; Value = $env:COMPUTERNAME }
)

function Write-Step([string]$Text) { Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $Text) }

# Sessions of this PC, by user name (WTS API: quser prints in the language of the PC).
if (-not ('FondationUi.Wts' -as [type])) {
    Add-Type -Namespace FondationUi -Name Wts -UsingNamespace System.Collections.Generic -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] struct Info { public int Id; public IntPtr Station; public int State; }
[DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSEnumerateSessionsW(IntPtr h, int r, int v, out IntPtr p, out int n);
[DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool WTSQuerySessionInformationW(IntPtr h, int id, int cls, out IntPtr p, out int n);
[DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
[DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSLogoffSession(IntPtr h, int id, bool wait);
/// "id|state|user" of every session someone is signed in to. State 0 is active, 4 disconnected.
public static string[] List() {
    var list = new List<string>();
    IntPtr p; int n;
    if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out p, out n)) throw new System.ComponentModel.Win32Exception();
    try {
        for (int i = 0; i < n; i++) {
            var s = (Info)Marshal.PtrToStructure(new IntPtr(p.ToInt64() + i * Marshal.SizeOf(typeof(Info))), typeof(Info));
            IntPtr u; int len;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, s.Id, 5, out u, out len)) continue;
            var name = Marshal.PtrToStringUni(u); WTSFreeMemory(u);
            if (!string.IsNullOrEmpty(name)) list.Add(s.Id + "|" + s.State + "|" + name);
        }
    } finally { WTSFreeMemory(p); }
    return list.ToArray();
}
public static bool Logoff(int id) { return WTSLogoffSession(IntPtr.Zero, id, true); }
[DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();

[StructLayout(LayoutKind.Sequential)] struct LsaString { public ushort Length, Max; public IntPtr Buffer; }
[StructLayout(LayoutKind.Sequential)] struct LsaAttributes { public int Length; public IntPtr Root, Name; public uint Attributes; public IntPtr Descriptor, Quality; }
[DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref LsaAttributes a, uint access, out IntPtr h);
[DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr h, ref LsaString key, IntPtr data);
[DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr h);
[DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);
static LsaString Str(string s) {
    return new LsaString { Length = (ushort)(s.Length * 2), Max = (ushort)(s.Length * 2 + 2), Buffer = Marshal.StringToHGlobalUni(s) };
}
[DllImport("advapi32.dll")] static extern uint LsaOpenSecret(IntPtr h, ref LsaString name, uint access, out IntPtr secret);
/// Whether Windows keeps a password for the automatic sign-in. It is not read.
public static bool HasLogonSecret() {
    var a = new LsaAttributes(); a.Length = Marshal.SizeOf(typeof(LsaAttributes));
    IntPtr h, secret;
    uint st = LsaOpenPolicy(IntPtr.Zero, ref a, 1, out h);
    if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
    var key = Str("DefaultPassword");
    try {
        st = LsaOpenSecret(h, ref key, 0x20000, out secret);
        if (st == 0) { LsaClose(secret); return true; }
        if (st == 0xC0000034) return false;
        throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
    } finally { Marshal.FreeHGlobal(key.Buffer); LsaClose(h); }
}
/// Sets the password of the automatic sign-in, or deletes it (null).
public static void SetLogonSecret(string value) {
    var a = new LsaAttributes(); a.Length = Marshal.SizeOf(typeof(LsaAttributes));
    IntPtr h;
    uint st = LsaOpenPolicy(IntPtr.Zero, ref a, 0x20, out h);
    if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
    var key = Str("DefaultPassword"); IntPtr data = IntPtr.Zero; var v = new LsaString();
    try {
        if (value != null) { v = Str(value); data = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(LsaString))); Marshal.StructureToPtr(v, data, false); }
        st = LsaStorePrivateData(h, ref key, data);
        // 0xC0000034: nothing to delete.
        if (st != 0 && !(value == null && st == 0xC0000034)) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
    } finally {
        if (value != null) { Marshal.ZeroFreeGlobalAllocUnicode(v.Buffer); Marshal.FreeHGlobal(data); }
        Marshal.FreeHGlobal(key.Buffer); LsaClose(h);
    }
}
'@
}

function Get-Sessions {
    foreach ($line in [FondationUi.Wts]::List()) {
        $f = $line -split '\|', 3
        [pscustomobject]@{ Id = [int]$f[0]; State = [int]$f[1]; User = $f[2] }
    }
}

function Remove-UiUser([string]$Name) {
    foreach ($s in @(Get-Sessions | Where-Object { $_.User -eq $Name })) { [void][FondationUi.Wts]::Logoff($s.Id) }
    for ($i = 0; $i -lt 40 -and @(Get-Sessions | Where-Object { $_.User -eq $Name }).Count; $i++) { Start-Sleep -Milliseconds 500 }
    $u = Get-LocalUser -Name $Name -ErrorAction SilentlyContinue
    if (-not $u) { return }
    # The profile is unloaded a moment after the sign-out.
    for ($i = 0; $i -lt 60; $i++) {
        $p = Get-CimInstance Win32_UserProfile -Filter "SID='$($u.SID.Value)'"
        if (-not $p) { break }
        try { $p | Remove-CimInstance -ErrorAction Stop } catch { Start-Sleep -Seconds 1 }
    }
    Remove-LocalUser -Name $Name
    if (Get-CimInstance Win32_UserProfile -Filter "SID='$($u.SID.Value)'") { Write-Warning "the profile of $Name could not be removed" }
}

# Sets registry values after writing what they were in $File: this run, or the next one when this
# one is cut, puts them back with Restore-Values.
function Set-Values([string]$File, $Values) {
    $saved = @(foreach ($p in $Values) {
        $newKey = -not (Test-Path $p.Path)
        $old = $null
        if (-not $newKey) { $old = (Get-Item $p.Path).GetValue($p.Name, $null) }
        @{ Path = $p.Path; Name = $p.Name; Old = $old; NewKey = $newKey }
    })
    ConvertTo-Json -InputObject $saved | Set-Content $File -Encoding UTF8
    foreach ($p in $Values) {
        if (-not (Test-Path $p.Path)) { New-Item -Path $p.Path -Force | Out-Null }
        $type = if ($p.Value -is [int]) { 'DWord' } else { 'String' }
        Set-ItemProperty -Path $p.Path -Name $p.Name -Value $p.Value -Type $type
    }
}

function Restore-Values([string]$File) {
    if (-not (Test-Path $File)) { return }
    foreach ($p in @(Get-Content -Raw $File | ConvertFrom-Json | ForEach-Object { $_ })) {
        if ($null -ne $p.Old) { Set-ItemProperty -Path $p.Path -Name $p.Name -Value $p.Old }
        else { Remove-ItemProperty -Path $p.Path -Name $p.Name -ErrorAction SilentlyContinue }
        if ($p.NewKey) { Remove-Item -Path $p.Path -ErrorAction SilentlyContinue }
    }
    Remove-Item $File
}

function Stop-Autologon {
    if (-not (Test-Path $autologonFile)) { return }
    # Not $null: PowerShell gives a .NET string parameter "" for it, and the secret would stay.
    [FondationUi.Wts]::SetLogonSecret([NullString]::Value)
    if ([FondationUi.Wts]::HasLogonSecret()) { throw "the password of the automatic sign-in could not be deleted (LSA secret DefaultPassword)" }
    Restore-Values $autologonFile
}
function Clear-Leftovers {
    Stop-Autologon
    foreach ($u in @(Get-LocalUser | Where-Object { $_.Name -like "$prefix*" })) {
        Write-Step "removing $($u.Name), left by a run that was cut"
        Remove-UiUser $u.Name
    }
    Get-ScheduledTask -TaskName 'FondationUi-*' -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false
    Restore-Values $policyFile
    Get-ChildItem $base -Directory -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this as an administrator or SYSTEM.' }
New-Item -ItemType Directory -Force $base | Out-Null
# One run at a time: the file is held open, and freed by Windows however the run ends.
try { $lock = [IO.File]::Open((Join-Path $base 'run.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
catch { throw 'Another UI session run is in progress on this PC.' }

$exitCode = 1
try {
    Clear-Leftovers
    $busy = @(Get-Sessions)
    if ($busy.Count) { throw "Someone is signed in ($(($busy | ForEach-Object { $_.User }) -join ', ')): this script does not take their session. Sign them out first." }

    # An automatic sign-in someone set up for this PC is not ours to replace.
    $now = Get-Item $winlogon
    if ($now.GetValue('AutoAdminLogon', '0') -eq '1' -or $null -ne $now.GetValue('DefaultPassword', $null)) { throw 'This PC already signs a user in automatically: turn that off first.' }
    if ([FondationUi.Wts]::HasLogonSecret()) { throw 'Windows keeps a password for an automatic sign-in on this PC (LSA secret DefaultPassword). It is not of this script, which would replace it: remove it first if nothing needs it.' }
    Set-Values $policyFile $policies
    $bytes = New-Object byte[] 24
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes); $rng.Dispose()
    $password = 'Aa1!' + [Convert]::ToBase64String($bytes)
    $secure = ConvertTo-SecureString $password -AsPlainText -Force
    $account = New-LocalUser -Name $user -Password $secure -Description 'Fondation UI test, removed after the run' -PasswordNeverExpires -UserMayNotChangePassword
    # Users, by SID: the group names follow the language of Windows.
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $account
    Write-Step "user $user made"

    New-Item -ItemType Directory -Force (Join-Path $run 'shots') | Out-Null
    & icacls.exe $run /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*$($account.SID.Value):(OI)(CI)M" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'icacls failed on the run folder' }
    foreach ($c in $Copy) { Copy-Item -LiteralPath $c -Destination $run -Recurse -Force }
    $inner = @{ Command = $Command; Variables = $Variables; ShotEvery = $ShotEvery; Width = $Width; Height = $Height }
    $inner | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $run 'run.json') -Encoding UTF8
    Set-Content (Join-Path $run 'run.ps1') -Encoding UTF8 -Value @'
$ErrorActionPreference = 'Stop'
$run = $PSScriptRoot
Set-Location $run
$code = 1
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
function Save-Desktop([string]$Name) {
    try {
        $r = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $b = New-Object System.Drawing.Bitmap $r.Width, $r.Height
        $g = [System.Drawing.Graphics]::FromImage($b)
        $g.CopyFromScreen($r.Location, [System.Drawing.Point]::Empty, $r.Size)
        $b.Save((Join-Path "$run\shots" $Name), [System.Drawing.Imaging.ImageFormat]::Png)
        $g.Dispose(); $b.Dispose()
    } catch { Add-Content "$run\output.txt" "screenshot $Name failed: $_" }
}
try {
    $c = Get-Content -Raw "$run\run.json" | ConvertFrom-Json
    # The nearest mode of the display that fits in the size asked for.
    Add-Type -Namespace FondationUi -Name Display -MemberDefinition @"
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Mode {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Device; public short Spec, Driver, Size, Extra; public int Fields;
    public int X, Y, Orientation, FixedOutput; public short Color, Duplex, YRes, TT, Collate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Form; public short LogPixels; public int Bpp, W, H, Flags, Hz, A, B, C, D, E, F, G, I; }
[DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettingsW(string d, int i, ref Mode m);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsW(ref Mode m, int flags);
[DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, IntPtr extra);
public static uint ForegroundProcess() { uint pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid); return pid; }
public static void Escape() { keybd_event(0x1B, 1, 0, IntPtr.Zero); keybd_event(0x1B, 1, 2, IntPtr.Zero); }
public static string Fit(int w, int h) {
    var m = new Mode(); m.Size = (short)Marshal.SizeOf(typeof(Mode)); var best = m;
    for (int i = 0; EnumDisplaySettingsW(null, i, ref m); i++)
        if (m.Bpp == 32 && m.W <= w && m.H <= h && (long)m.W * m.H > (long)best.W * best.H) best = m;
    if (best.W == 0) return "display size unchanged";
    return "display " + best.W + "x" + best.H + " (code " + ChangeDisplaySettingsW(ref best, 0) + ")";
}
"@
    # A display that has just changed hands refuses for a moment.
    for ($i = 0; $i -lt 20; $i++) {
        $display = [FondationUi.Display]::Fit($c.Width, $c.Height)
        if ($display -notmatch 'code -') { break }
        Start-Sleep -Milliseconds 500
    }
    Set-Content "$run\display.txt" $display
    $env:FONDATION_UI_RUN = $run
    $env:FONDATION_UI_SHOTS = "$run\shots"
    foreach ($v in $c.Variables.PSObject.Properties) { Set-Item "env:$($v.Name)" ([string]$v.Value) }
    # In a file: the command line needs no quoting. The exit code is that of its last program.
    $body = "`$ProgressPreference = 'SilentlyContinue'`r`n`$global:LASTEXITCODE = 0`r`n" + $c.Command + "`r`nif (-not `$?) { if (`$LASTEXITCODE) { exit `$LASTEXITCODE }; exit 1 }`r`nexit `$LASTEXITCODE"
    Set-Content "$run\command.ps1" $body -Encoding UTF8
    # Programs that start with every account (a tray app that opens its welcome window) would cover
    # what is tested: they are ended here, in this session only, whenever they come.
    $autostart = @(
        foreach ($k in 'SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run') {
            $key = Get-Item "HKLM:\$k" -ErrorAction SilentlyContinue
            if ($key) { foreach ($n in $key.Property) { if ([string]$key.GetValue($n) -match '([^\\"]+)\.exe') { $Matches[1] } } }
        }
        $shell = New-Object -ComObject WScript.Shell
        Get-ChildItem "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp" -Filter *.lnk -ErrorAction SilentlyContinue |
            ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($shell.CreateShortcut($_.FullName).TargetPath) }
    ) | Where-Object { $_ }
    $mine = (Get-Process -Id $PID).SessionId
    $p = Start-Process cmd.exe -PassThru -NoNewWindow -ArgumentList "/d /c powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$run\command.ps1`" > `"$run\output.txt`" 2>&1"
    $null = $p.Handle
    $n = 0; $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not $p.WaitForExit(500)) {
        # Windows opens the Start menu by itself at the first logon of an account, some time after it.
        $front = Get-Process -Id ([FondationUi.Display]::ForegroundProcess()) -ErrorAction SilentlyContinue
        if ($front -and $front.ProcessName -in "StartMenuExperienceHost", "SearchHost") { [FondationUi.Display]::Escape() }
        if ($autostart) { Get-Process $autostart -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $mine } | Stop-Process -Force -ErrorAction SilentlyContinue }
        if ($c.ShotEvery -gt 0 -and $clock.Elapsed.TotalSeconds -ge $c.ShotEvery) { $n++; Save-Desktop ('desktop-{0:000}.png' -f $n); $clock.Restart() }
    }
    $code = $p.ExitCode
} catch { Add-Content "$run\output.txt" "ui-session: $_" }
Save-Desktop 'desktop-end.png'
# Written aside then moved: the other side never reads half a file.
Set-Content "$run\exit.tmp" $code
Move-Item "$run\exit.tmp" "$run\exit.txt" -Force
'@

    try {
        # Before the secret: a run cut between the two leaves the file that says to delete it.
        Set-Values $autologonFile $autologon
        [FondationUi.Wts]::SetLogonSecret($password)
        # Windows signs in automatically once per start, and remembers it here.
        Remove-Item "$winlogon\AutoLogonChecked" -Recurse -ErrorAction SilentlyContinue
        $console = [int][FondationUi.Wts]::WTSGetActiveConsoleSessionId()
        if ($console -gt 0) { [void][FondationUi.Wts]::Logoff($console) }

        $clock = [Diagnostics.Stopwatch]::StartNew()
        $session = $null
        while (-not $session -and $clock.Elapsed.TotalSeconds -lt 180) {
            Start-Sleep -Milliseconds 500
            $session = Get-Sessions | Where-Object { $_.User -eq $user -and $_.State -eq 0 } | Select-Object -First 1
            if ($session -and -not @(Get-Process explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session.Id }).Count) { $session = $null }
        }
    } finally { Stop-Autologon; $password = $null }
    if (-not $session) { throw "no desktop after $([int]$clock.Elapsed.TotalSeconds) s" }    Write-Step "session $($session.Id) ready after $([int]$clock.Elapsed.TotalSeconds) s"
    Start-Sleep -Seconds 3

    # An interactive token task runs in the session of the user, with its standard rights.
    $action = New-ScheduledTaskAction -Execute 'conhost.exe' -WorkingDirectory $run -Argument "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$run\run.ps1`""
    $principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$user" -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 5
    Register-ScheduledTask -TaskName $task -Action $action -Principal $principal -Settings $settings | Out-Null
    Start-ScheduledTask -TaskName $task
    Write-Step 'command started'

    $clock.Restart()
    $exitFile = Join-Path $run 'exit.txt'
    while (-not (Test-Path $exitFile)) {
        if (-not @(Get-Sessions | Where-Object { $_.User -eq $user }).Count) { throw 'the session ended while the command ran' }
        if ($clock.Elapsed.TotalSeconds -gt $TimeoutSec) { throw "the command did not end within $TimeoutSec s" }
        Start-Sleep -Milliseconds 300
    }
    $exitCode = [int](Get-Content $exitFile | Select-Object -First 1)
    Write-Step "command ended with exit code $exitCode after $([int]$clock.Elapsed.TotalSeconds) s"
} finally {
    # Each step on its own: one that fails never keeps the next from running.
    function Invoke-Cleanup([string]$What, [scriptblock]$Block) {
        try { & $Block } catch { Write-Warning "cleanup, ${What}: $($_.Exception.Message)" }
    }
    Invoke-Cleanup 'the results' {
        if (Test-Path $run) {
            New-Item -ItemType Directory -Force $Out | Out-Null
            Get-ChildItem (Join-Path $run 'shots') -Filter *.png -ErrorAction SilentlyContinue | Copy-Item -Destination $Out -Force
            foreach ($f in 'output.txt', 'exit.txt', 'display.txt') { if (Test-Path "$run\$f") { Copy-Item "$run\$f" $Out -Force } }
        }
    }
    Invoke-Cleanup 'the task' { Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false }
    Invoke-Cleanup 'the session and the user' { Remove-UiUser $user }
    Invoke-Cleanup 'the automatic sign-in' { Stop-Autologon }
    Invoke-Cleanup 'the first-logon policies' { Restore-Values $policyFile }
    Invoke-Cleanup 'the run folder' {
        for ($i = 0; $i -lt 20 -and (Test-Path $run); $i++) {
            Remove-Item -LiteralPath $run -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path $run) { Start-Sleep -Milliseconds 500 }
        }
        if (Test-Path $run) { Write-Warning "could not remove $run" }
    }
    $lock.Dispose()
    if (Test-Path (Join-Path $Out 'output.txt')) { Get-Content (Join-Path $Out 'output.txt') | ForEach-Object { Write-Host "    $_" } }
    Write-Step "results in $Out"
}
exit $exitCode
