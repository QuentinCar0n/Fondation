<#
.SYNOPSIS
End-to-end run of the release fondationd on Windows with real Claude Code turns.

.DESCRIPTION
Builds the release zip (scripts/release/build-daemon.sh windows), unpacks it in a throwaway
folder whose path holds a space and an accent, and starts fondationd-launcher.exe the way the
logon task does (up --data-dir "<dir>" --port <free port>), in the environment of a plain user
session: the machine and user variables and the few a logon session sets (USERPROFILE,
APPDATA, LOCALAPPDATA, USERNAME, SystemRoot...), never this script's own; no HOME, CLAUDECODE,
CLAUDE_CODE_*, NoDefaultCurrentDirectoryInExePath, and nothing of Git's usr, ucrt64 or mingw64
folders in PATH (the run stops if any is left). The sign-in token goes to the launcher only.

For each way of installing Claude Code it makes a pairing link (GET /api/pair/scoped), runs
`dotnet test --filter DaemonE2E` on windows/Fondation.Core.Tests with FONDATION_E2E_PAIR_LINK,
approves the pairing request (/api/pair/requests/{id}/approve), and answers the test's steps.
In both, a command of a supervised thread waits for its approval card, then runs once approved;
another one is refused and must not run.
- native: the claude.exe found on this PC, the full scenario. After the turn stopped while its
  reply is written, every agent process seen in the pass (claude, node, cmd, powershell, bash;
  orphans included) must be gone within 10 s of the stop. The daemon is killed by its process
  id and started again by the launcher.
- npm: the current Node LTS from nodejs.org (SHA-256 checked) and @anthropic-ai/claude-code in a
  throwaway prefix, found as a user without the native install finds it: no program path in
  the provider, a profile of its own (no ~\.local\bin), the prefix and node first in PATH. The
  first turn and the two commands, run by a program of that package.
The program of a turn is the process with the turn's arguments (stream-json). At the end of a
pass the launcher is stopped and no process of the pass may remain.

The finally block ends what the run started even when the launcher's job did not (every process
seen that still runs, every program under the run folder; a process is killed only when its id
still names the same process), looks for the sign-in token in every file of the run and of
Claude's session folders of the run (after a failure too), then removes the folder, the
Defender exclusion (-ExcludeData) and those session folders; each step goes on when another
fails. No scheduled task is created. Runs in Windows PowerShell 5.1 and in PowerShell 7, from
PowerShell or Git Bash. Not run in CI.

~\.claude.json is not edited: every running Claude Code (the user's own sessions too) rewrites
it whole and without a lock, so a read-modify-write here could drop one of their updates.
Claude Code 2.1 in print mode (-p, what the daemon runs) writes no entry of the run folder in
it; the run fails if the file ever names the run, so a change of that is seen, not hidden.

Needs: Git for Windows (bash), the Rust toolchain, the .NET 9 SDK, uniffi-bindgen-cs (as
scripts/client-core/windows-smoke.ps1), Claude Code signed in (claude auth login) or
CLAUDE_CODE_OAUTH_TOKEN set, and an administrator for -ExcludeData.

.PARAMETER Install
native, npm or both (default).

.PARAMETER NodeZip
A Node zip already downloaded; used when its SHA-256 is the one nodejs.org publishes for the
current LTS, else the zip is downloaded.

.PARAMETER ReleaseZip
A zip made by build-daemon.sh windows; built here when absent.

.PARAMETER ExcludeData
Adds a Defender exclusion on each data folder for the run (removed at the end).

.PARAMETER Summary
Writes the timings of the run to this JSON file.
#>
[CmdletBinding()]
param(
    [ValidateSet('native', 'npm', 'both')][string]$Install = 'both',
    [string]$NodeZip,
    [string]$ReleaseZip,
    [switch]$ExcludeData,
    [string]$Summary
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 2
Add-Type -AssemblyName System.Net.Http
Add-Type -AssemblyName System.IO.Compression.FileSystem

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$e = [char]0xE9
$runId = 'fondation-e2e-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
# A space and an accent in every path of the run.
$root = Join-Path ([IO.Path]::GetTempPath()) "$runId d${e}mon"
# The sign-in token is read once and leaves this script's environment at once: only the
# launcher (Get-UserEnv) and `claude auth status` get it back; builds, npm and dotnet never do.
$token = $env:CLAUDE_CODE_OAUTH_TOKEN
Remove-Item env:CLAUDE_CODE_OAUTH_TOKEN -ErrorAction SilentlyContinue
$agentNames = @('claude.exe', 'node.exe', 'cmd.exe', 'powershell.exe', 'pwsh.exe', 'bash.exe')
$taskName = '\Fondation\fondationd'
$http = New-Object System.Net.Http.HttpClient
$http.Timeout = [TimeSpan]::FromSeconds(60)

$state = @{
    Launcher = $null; DaemonPid = 0; DaemonProc = $null; Base = ''; ApiToken = ''; Test = $null
    Exclusions = @(); EnvSet = @(); Timings = [ordered]@{}; Seen = @{}; AllSeen = @{}; Data = ''
    Pass = ''; Late = @()
}
# What a logon session sets besides the machine and user variables.
$sessionVars = @('USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'USERNAME', 'USERDOMAIN',
    'USERDOMAIN_ROAMINGPROFILE', 'COMPUTERNAME', 'HOMEDRIVE', 'HOMEPATH', 'LOGONSERVER', 'SystemRoot',
    'SystemDrive', 'windir', 'ProgramData', 'ProgramFiles', 'ProgramFiles(x86)', 'ProgramW6432',
    'CommonProgramFiles', 'CommonProgramFiles(x86)', 'CommonProgramW6432', 'ALLUSERSPROFILE', 'PUBLIC',
    'SESSIONNAME')
# Git for Windows' own tool folders: never in a user's PATH.
$gitToolDirs = @('usr', 'ucrt64', 'mingw64', 'mingw32', 'clang64', 'clangarm64')

function Write-Step([string]$Text) { Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $Text) }

# A native program's exit code; Windows PowerShell 5.1 turns its stderr into errors otherwise.
function Invoke-Native([scriptblock]$Block, [switch]$Quiet) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    try { if ($Quiet) { & $Block *> $null } else { & $Block } } finally { $ErrorActionPreference = $saved }
    $LASTEXITCODE
}

function Test-Task { (Invoke-Native { schtasks.exe /Query /TN $taskName } -Quiet) -eq 0 }

function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $l.Start()
    try { $l.LocalEndpoint.Port } finally { $l.Stop() }
}

# The daemon's API: UTF-8 both ways (paths hold accents), with the daemon's API token.
function Invoke-Api([string]$Method, [string]$Path, $Body = $null) {
    $req = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::new($Method)), ($state.Base + $Path)
    if ($state.ApiToken) {
        $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue 'Bearer', $state.ApiToken
    }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 20 -Compress
        $req.Content = New-Object System.Net.Http.StringContent $json, ([Text.Encoding]::UTF8), 'application/json'
    }
    $resp = $http.SendAsync($req).GetAwaiter().GetResult()
    $text = [Text.Encoding]::UTF8.GetString($resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
    if (-not $resp.IsSuccessStatusCode) { throw "$Method $Path answered $([int]$resp.StatusCode): $text" }
    # Assigned first, so an array comes out as its items in Windows PowerShell 5.1 too.
    if ($text) { $value = $text | ConvertFrom-Json; return $value }
}

function Get-Procs {
    @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, ExecutablePath, CommandLine, CreationDate)
}

# The processes started under $RootId (a child is never older than its parent: no reused id).
function Get-Descendants([int]$RootId, $All) {
    $out = @()
    $top = $All | Where-Object { $_.ProcessId -eq $RootId } | Select-Object -First 1
    if (-not $top) { return $out }
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($top)
    while ($queue.Count -gt 0) {
        $p = $queue.Dequeue()
        foreach ($c in $All | Where-Object { $_.ParentProcessId -eq $p.ProcessId -and $_.CreationDate -ge $p.CreationDate }) {
            $out += $c
            $queue.Enqueue($c)
        }
    }
    $out
}

# Stops the process `$P` (a Win32_Process entry) when it still runs: only when the live process
# of that id started at the same time, so an id given to another process is never killed.
function Stop-Seen($P) {
    $proc = Get-Process -Id $P.ProcessId -ErrorAction SilentlyContinue
    if (-not $proc) { return }
    try { $started = $proc.StartTime } catch { return }
    if ([Math]::Abs(($started - $P.CreationDate).TotalMilliseconds) -gt 100) { return }
    try { $proc.Kill() } catch { }
    $proc.WaitForExit(10000) | Out-Null
}

# Whether the process of entry `$P` still runs (same id, same creation date).
function Test-Alive($P, $All) {
    [bool]($All | Where-Object { $_.ProcessId -eq $P.ProcessId -and $_.CreationDate -eq $P.CreationDate } | Select-Object -First 1)
}

# Git for Windows' root: the first folder above git.exe that holds cmd\git.exe or bin\bash.exe
# (git.exe is Git\cmd\git.exe from PowerShell, Git\ucrt64\bin or mingw64\bin from Git Bash;
# MinGit has no bash). $null without Git; bash is required only where it is used.
function Get-GitRoot {
    $git = Get-Command git.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { return $null }
    $d = Split-Path $git.Source
    while ($d) {
        if ((Test-Path (Join-Path $d 'cmd\git.exe')) -or (Test-Path (Join-Path $d 'bin\bash.exe'))) { return $d.TrimEnd('\') }
        $up = Split-Path $d
        if (-not $up -or $up -eq $d) { break }
        $d = $up
    }
    $null
}
$gitRoot = Get-GitRoot

# A folder of Unix tools of any Git or MSYS2, whichever Git was found: one that holds
# msys-2.0.dll, or one under a root that has both bin\bash.exe and usr\bin (its cmd folder,
# what Git's installer puts in PATH, aside).
function Test-UnixTools([string]$Dir) {
    if (Test-Path -LiteralPath (Join-Path $Dir 'msys-2.0.dll')) { return $true }
    $d = $Dir.TrimEnd('\')
    $up = Split-Path $d
    while ($up -and $up -ne $d) {
        if ((Test-Path -LiteralPath (Join-Path $up 'bin\bash.exe')) -and (Test-Path -LiteralPath (Join-Path $up 'usr\bin'))) {
            return -not $Dir.TrimEnd('\').Equals((Join-Path $up 'cmd'), [StringComparison]::OrdinalIgnoreCase)
        }
        $d = $up
        $up = Split-Path $d
    }
    $false
}

function Test-GitTool([string]$Dir) {
    if (-not $gitRoot) { return $false }
    $d = $Dir.TrimEnd('\') + '\'
    foreach ($sub in $gitToolDirs) {
        if ($d.StartsWith("$gitRoot\$sub\", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

# The environment of a plain user session: the machine and user variables (PATH: the machine's
# then the user's), the few a logon session sets, never this script's own. $PathFirst goes first
# in PATH; $Profile replaces the profile folders; $SignIn adds the sign-in token (launcher only).
function Get-UserEnv([string[]]$PathFirst, [hashtable]$Profile = $null, [switch]$SignIn) {
    $vars = @{}
    foreach ($scope in @('Machine', 'User')) {
        foreach ($item in [Environment]::GetEnvironmentVariables($scope).GetEnumerator()) {
            if ([string]$item.Key -ne 'Path') { $vars[[string]$item.Key] = [string]$item.Value }
        }
    }
    foreach ($k in $sessionVars) {
        $v = [Environment]::GetEnvironmentVariable($k)
        if ($v) { $vars[$k] = $v }
    }
    foreach ($k in @($vars.Keys)) {
        $drop = $k -in @('HOME', 'CLAUDECODE', 'CLAUDE_PID', 'NoDefaultCurrentDirectoryInExePath') -or
            $k -like 'CLAUDE_CODE_*' -or $k -like 'FONDATION_*'
        if ($drop) { $vars.Remove($k) }
    }
    $path = @([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';') +
        @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';')
    $kept = @($path | Where-Object { $_ -and -not (Test-GitTool $_) })
    if ($Profile) {
        # Out of reach: the real profile's programs (the native claude.exe in ~\.local\bin).
        $real = $env:USERPROFILE.TrimEnd('\') + '\'
        $kept = @($kept | Where-Object { -not ($_.TrimEnd('\') + '\').StartsWith($real, [StringComparison]::OrdinalIgnoreCase) })
        foreach ($k in $Profile.Keys) { $vars[$k] = $Profile[$k] }
    }
    $vars['Path'] = (@($PathFirst) + $kept) -join ';'
    # Checked on the final PATH, apart from the filter above: another Git, an MSYS2.
    $left = @($vars['Path'] -split ';' | Where-Object { $_ -and (Test-UnixTools $_) })
    if ($left.Count -gt 0) { throw "Unix tools of a Git or MSYS2 are still in the daemon's PATH: $($left -join ';')" }
    if ($SignIn -and $token) { $vars['CLAUDE_CODE_OAUTH_TOKEN'] = $token }
    $vars['TEMP'] = Join-Path $root 'tmp'
    $vars['TMP'] = $vars['TEMP']
    $vars
}

function New-StartInfo([string]$File, [string]$Arguments, [hashtable]$Vars, [string]$Dir) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo $File, $Arguments
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $Dir
    $psi.EnvironmentVariables.Clear()
    foreach ($k in $Vars.Keys) { $psi.EnvironmentVariables[$k] = $Vars[$k] }
    $psi
}

# Claude Code is signed in when the token is set or `claude auth status` says so.
function Assert-SignedIn {
    if ($token) { return }
    $vars = Get-UserEnv @()
    $claude = $null
    foreach ($d in $vars['Path'] -split ';') {
        if ($d -and (Test-Path (Join-Path $d 'claude.exe'))) { $claude = Join-Path $d 'claude.exe'; break }
    }
    $signedIn = $false
    if ($claude) {
        $psi = New-StartInfo $claude 'auth status' $vars $env:USERPROFILE
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit(60000) | Out-Null
        try { $signedIn = [bool]($out | ConvertFrom-Json).loggedIn } catch { $signedIn = $false }
    }
    if (-not $signedIn) { throw 'Claude is not signed in: run claude auth login or set CLAUDE_CODE_OAUTH_TOKEN' }
}

function Build-Programs {
    $zip = $ReleaseZip
    if (-not $zip) {
        $out = Join-Path $root 'release'
        $bash = $null
        if ($gitRoot) { $bash = Join-Path $gitRoot 'bin\bash.exe' }
        if (-not $bash -or -not (Test-Path $bash)) { throw 'Git for Windows with bash is needed to build the release zip (or give -ReleaseZip)' }
        Write-Step 'building the release zip'
        $code = Invoke-Native { & $bash (Join-Path $repo 'scripts/release/build-daemon.sh') windows $out *> (Join-Path $root 'build.log') }
        if ($code -ne 0) { throw "build-daemon.sh failed ($code), see $(Join-Path $root 'build.log')" }
        $zip = Join-Path $out 'fondationd-x86_64-pc-windows-msvc.zip'
    }
    $programs = Join-Path $root "Programmes Fondation ${e}t${e}"
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $programs)
    $programs
}

function Build-Client {
    Write-Step 'building fondation-client-core and the C# test'
    if ((Invoke-Native { cargo build -p fondation-client-core *> (Join-Path $root 'client-build.log') }) -ne 0) {
        throw "cargo build -p fondation-client-core failed, see $(Join-Path $root 'client-build.log')"
    }
    $target = $env:CARGO_TARGET_DIR
    if (-not $target) { $target = Join-Path $repo 'target' }
    $gen = Join-Path $repo 'windows\Fondation.Core\Generated'
    if (Test-Path $gen) { Remove-Item -Recurse -Force $gen }
    New-Item -ItemType Directory -Force $gen | Out-Null
    if ((Invoke-Native { uniffi-bindgen-cs --library (Join-Path $target 'debug\fondation_client_core.dll') --out-dir $gen *> $null }) -ne 0) {
        throw 'uniffi-bindgen-cs failed (install it as scripts/client-core/windows-smoke.ps1 does)'
    }
    if ((Invoke-Native { dotnet build (Join-Path $repo 'windows\Fondation.Core.Tests') *> (Join-Path $root 'dotnet-build.log') }) -ne 0) {
        throw "dotnet build failed, see $(Join-Path $root 'dotnet-build.log')"
    }
}

# The current Node LTS for this machine from nodejs.org, its SHA-256 checked, then
# @anthropic-ai/claude-code in a throwaway npm prefix. Returns the node folder and the prefix.
function Install-NpmClaude {
    $arch = @{ 'AMD64' = 'x64'; 'ARM64' = 'arm64'; 'x86' = 'x86' }[$env:PROCESSOR_ARCHITECTURE]
    # Assigned first: Windows PowerShell 5.1 passes a JSON array down a pipe as one object.
    $index = Invoke-RestMethod 'https://nodejs.org/dist/index.json'
    $lts = @($index | Where-Object { $_.lts })[0]
    $name = "node-$($lts.version)-win-$arch"
    $sums = (Invoke-WebRequest "https://nodejs.org/dist/$($lts.version)/SHASUMS256.txt" -UseBasicParsing).Content
    $line = @($sums -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape("$name.zip"))\s*$" })
    if ($line.Count -ne 1) { throw "no published SHA-256 for $name.zip" }
    $want = ($line[0] -split '\s+')[0].ToLower()
    $zip = $NodeZip
    if (-not $zip -or (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower() -ne $want) {
        $zip = Join-Path $root "$name.zip"
        Write-Step "downloading $name.zip"
        Invoke-WebRequest "https://nodejs.org/dist/$($lts.version)/$name.zip" -OutFile $zip -UseBasicParsing
    }
    if ((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower() -ne $want) { throw "$name.zip does not have the published SHA-256" }
    Write-Step "Node $($lts.version) ($($lts.lts)), SHA-256 checked against nodejs.org"
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, (Join-Path $root 'node'))
    $node = Join-Path $root "node\$name"
    $prefix = Join-Path $root "npm pr${e}fixe"
    $saved = @{ Path = $env:Path; npm_config_cache = $env:npm_config_cache; npm_config_update_notifier = $env:npm_config_update_notifier }
    try {
        $env:Path = "$node;$env:Path"
        $env:npm_config_cache = Join-Path $root 'npm-cache'
        $env:npm_config_update_notifier = 'false'
        Write-Step 'npm install -g @anthropic-ai/claude-code in a throwaway prefix'
        $log = Join-Path $root 'npm-install.log'
        $code = Invoke-Native { & (Join-Path $node 'node.exe') (Join-Path $node 'node_modules\npm\bin\npm-cli.js') install -g --prefix $prefix --no-fund --no-audit '@anthropic-ai/claude-code' *> $log }
        if ($code -ne 0) { throw "npm install failed ($code), see $log" }
    } finally {
        foreach ($k in $saved.Keys) { Set-Item "env:$k" -Value $saved[$k] -ErrorAction SilentlyContinue; if ($null -eq $saved[$k]) { Remove-Item "env:$k" -ErrorAction SilentlyContinue } }
    }
    $shim = Join-Path $prefix 'claude.cmd'
    if (-not (Test-Path $shim)) { throw "npm did not install $shim" }
    @{ Node = $node; Prefix = $prefix; Shim = $shim }
}

function Wait-Daemon([int]$NotPid, [int]$Seconds) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        if ($state.Launcher.HasExited) { throw "the launcher exited ($($state.Launcher.ExitCode))" }
        $d = @(Get-Procs | Where-Object { $_.ParentProcessId -eq $state.Launcher.Id -and $_.Name -eq 'fondationd.exe' -and $_.ProcessId -ne $NotPid })
        if ($d.Count -gt 0) {
            try {
                Invoke-Api GET '/api/health' | Out-Null
                $state.DaemonPid = [int]$d[0].ProcessId
                # Held open: its id cannot be given to another process while the script runs.
                $state.DaemonProc = Get-Process -Id $state.DaemonPid
                $null = $state.DaemonProc.Handle
                return $clock.ElapsedMilliseconds
            } catch { }
        }
        Start-Sleep -Milliseconds 200
    }
    throw "the daemon did not answer within $Seconds s"
}

function Save-Seen {
    $all = Get-Procs
    foreach ($p in Get-Descendants $state.Launcher.Id $all) {
        $key = "$($p.ProcessId)/$($p.CreationDate.Ticks)"
        if (-not $state.Seen.ContainsKey($key)) { $state.Seen[$key] = $p; $state.AllSeen[$key] = $p }
    }
    $all
}

function Approve-Pairing {
    foreach ($r in @(Invoke-Api GET '/api/pair/requests')) {
        if ($null -eq $r) { continue }
        $list = $r
        if ($r.PSObject.Properties['requests']) { $list = $r.requests }
        foreach ($x in @($list)) {
            $status = 'pending'
            if ($x.PSObject.Properties['status'] -and $x.status) { $status = $x.status }
            if ($status -eq 'pending') {
                Invoke-Api POST "/api/pair/requests/$($x.id)/approve" @{} | Out-Null
                Write-Step "pairing request $($x.id) approved"
            }
        }
    }
}

# Whether the file at $Path holds $Needle, as UTF-8 (or ASCII) or as UTF-16 text. Opened with
# read, write and delete sharing, so a file the daemon or Claude still holds is searched too;
# read in chunks, whatever its size. An error (a file that cannot be opened) is thrown.
function Test-FileHolds([string]$Path, [string]$Needle) {
    $latin = [Text.Encoding]::GetEncoding(28591)
    $patterns = @(
        $latin.GetString([Text.Encoding]::UTF8.GetBytes($Needle)),
        $latin.GetString([Text.Encoding]::Unicode.GetBytes($Needle)))
    $keep = ($patterns | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum - 1
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try {
        $buf = New-Object byte[] (4MB)
        $tail = ''
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            $text = $tail + $latin.GetString($buf, 0, $n)
            foreach ($pat in $patterns) { if ($text.Contains($pat)) { return $true } }
            $tail = $text.Substring([Math]::Max(0, $text.Length - $keep))
        }
        $false
    } finally { $fs.Dispose() }
}

# The sign-in token and the daemon's API token replaced by ***.
function Hide-Secrets([string]$Text) {
    if ($token) { $Text = $Text.Replace($token, '***') }
    if ($state.ApiToken) { $Text = $Text.Replace($state.ApiToken, '***') }
    $Text
}

function Get-Short($Value, [int]$Max) {
    $text = [string]$Value
    if ($Value -isnot [string]) { $text = $Value | ConvertTo-Json -Depth 8 -Compress }
    if ($text.Length -gt $Max) { $text = $text.Substring(0, $Max) + '...' }
    Hide-Secrets $text
}

# A failed pass, while its daemon still runs: the threads with their state and timeline, the
# processes under the launcher, the end of every log of the data folder.
function Show-Failure {
    if (-not $state.Launcher -or $state.Launcher.HasExited) { return }
    Write-Step "[$($state.Pass)] failed: what the daemon shows"
    try {
        $shell = Invoke-Api GET '/api/shell'
        foreach ($t in @($shell.active_threads)) {
            if ($null -eq $t) { continue }
            Write-Host "  thread $($t.id): $(Get-Short $t 1500)"
            $page = Invoke-Api GET "/api/threads/$($t.id)?limit=400"
            if ($page.PSObject.Properties['thread']) { Write-Host "    state: $(Get-Short $page.thread 2000)" }
            foreach ($i in @($page.items)) {
                if ($null -ne $i) { Write-Host "    item $(Get-Short $i 400)" }
            }
        }
    } catch { Write-Host "  daemon API: $(Hide-Secrets "$_")" }
    $all = Get-Procs
    foreach ($p in Get-Descendants $state.Launcher.Id $all) {
        Write-Host "  process $($p.ProcessId) (parent $($p.ParentProcessId)) $($p.Name): $(Get-Short $p.CommandLine 300)"
    }
    $logs = Join-Path $state.Data 'logs'
    foreach ($f in @(Get-ChildItem $logs -File -ErrorAction SilentlyContinue)) {
        Write-Host "  --- last 80 lines of $($f.Name)"
        Get-Content $f.FullName -Tail 80 -Encoding UTF8 | ForEach-Object { Write-Host "  $(Hide-Secrets $_)" }
    }
}

function Write-Answer([string]$Signals, [string]$Name, [bool]$Ok, [string]$Text) {
    $suffix = 'failed'
    if ($Ok) { $suffix = 'done' }
    [IO.File]::WriteAllText((Join-Path $Signals "$Name.$suffix"), $Text)
    Write-Step "$Name -> ${suffix}: $Text"
}

# After the stopped turn: within 10 s of the stop (its time is in the request), every agent
# process seen during the pass is gone, orphans included, and none runs under the daemon.
function Test-Stopped([string]$Signals) {
    $stopMs = [long]([IO.File]::ReadAllText((Join-Path $Signals 'stopped.request')).Trim())
    $deadline = $stopMs + 10000
    do {
        $all = Save-Seen
        $left = @($state.Seen.Values | Where-Object { $_.Name -in $agentNames -and (Test-Alive $_ $all) })
        $left += @(Get-Descendants $state.DaemonPid $all | Where-Object { $_.Name -in $agentNames })
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ($left.Count -eq 0) { return Write-Answer $Signals 'stopped' $true "no agent process left $($now - $stopMs) ms after the stop" }
        Start-Sleep -Milliseconds 250
    } while ($now -lt $deadline)
    Write-Answer $Signals 'stopped' $false ('still running 10 s after the stop: ' + (($left | ForEach-Object { "$($_.Name) $($_.ProcessId)" } | Sort-Object -Unique) -join ', '))
}

# The daemon killed by its process id; the launcher starts it again.
function Restart-Daemon([string]$Signals) {
    $old = $state.DaemonPid
    # The Process object held since the daemon answered: never another process of that id.
    $state.DaemonProc.Kill()
    $state.DaemonProc.WaitForExit(10000) | Out-Null
    try {
        $ms = Wait-Daemon $old 90
        Write-Answer $Signals 'restart' $true "daemon $old killed, $($state.DaemonPid) up again through launcher $($state.Launcher.Id) in $ms ms"
    } catch {
        Write-Answer $Signals 'restart' $false "$_"
    }
}

# $Prefix: the npm pass (its own profile, the native claude.exe out of reach, the program that
# runs the turn must be under that prefix).
function Invoke-Pass([string]$Name, [string]$Scenario, [string[]]$PathFirst, [string]$Prefix, [string]$Programs) {
    $pass = Join-Path $root $Name
    $data = Join-Path $pass "donn${e}es"
    $project = Join-Path $pass "Projet ${e}t${e}"
    $signals = Join-Path $pass 'signals'
    foreach ($d in @($data, $project, $signals, (Join-Path $root 'tmp'))) { New-Item -ItemType Directory -Force $d | Out-Null }
    if ($ExcludeData) {
        Add-MpPreference -ExclusionPath $data
        $state.Exclusions += $data
        Write-Step "Defender exclusion added on $data"
    }
    $state.Data = $data
    $state.Pass = $Name
    $port = Get-FreePort
    $state.Base = "http://127.0.0.1:$port"
    $state.ApiToken = ''
    $state.Seen = @{}
    $profileVars = $null
    if ($Prefix) {
        # A user without the native install: a profile of its own, without ~\.local\bin.
        $home2 = Join-Path $pass "profil ${e}"
        foreach ($d in @('AppData\Roaming', 'AppData\Local')) { New-Item -ItemType Directory -Force (Join-Path $home2 $d) | Out-Null }
        $profileVars = @{
            USERPROFILE = $home2; APPDATA = (Join-Path $home2 'AppData\Roaming'); LOCALAPPDATA = (Join-Path $home2 'AppData\Local')
            HOMEDRIVE = $home2.Substring(0, 2); HOMEPATH = $home2.Substring(2)
        }
    }
    $vars = Get-UserEnv $PathFirst $profileVars -SignIn
    # The arguments `fondationd service install` writes in the logon task (service_args).
    $launcherExe = Join-Path $Programs 'fondationd-launcher.exe'
    $state.Launcher = [Diagnostics.Process]::Start((New-StartInfo $launcherExe "up --data-dir `"$data`" --port $port" $vars $data))
    Write-Step "[$Name] launcher $($state.Launcher.Id) started on port $port"
    $state.Timings["$Name-start-ms"] = Wait-Daemon 0 120
    Write-Step "[$Name] daemon $($state.DaemonPid) answers after $($state.Timings["$Name-start-ms"]) ms"
    $state.ApiToken = ([IO.File]::ReadAllText((Join-Path $data 'api-token'))).Trim()

    $claude = @(Invoke-Api GET '/api/providers') | Where-Object { $_.driver_kind -eq 'claude' } | Select-Object -First 1
    if (-not $claude) { throw 'the daemon lists no Claude provider' }
    $model = @($claude.models | Where-Object { $_.id -match 'haiku' } | ForEach-Object { $_.id }) | Select-Object -First 1
    Write-Step "[$Name] provider $($claude.instance_id), model $model"
    Invoke-Api POST '/api/dispatch' @{
        idempotency_key = "e2e_$([guid]::NewGuid().ToString('N'))"
        command         = @{ type = 'create_project'; project_id = 'prj_e2e'; name = 'Projet e2e'; root_path = $project }
    } | Out-Null
    $link = (Invoke-Api GET '/api/pair/scoped?scopes=all&label=e2e-windows&host=127.0.0.1').uri

    $testVars = @{
        FONDATION_E2E_PAIR_LINK = $link; FONDATION_E2E_PROVIDER = $claude.instance_id
        FONDATION_E2E_MODEL = $model; FONDATION_E2E_SCENARIO = $Scenario; FONDATION_E2E_SIGNALS = $signals
        FONDATION_E2E_URL = $state.Base
    }
    foreach ($k in $testVars.Keys) { Set-Item "env:$k" -Value $testVars[$k]; $state.EnvSet += $k }
    $testLog = Join-Path $pass 'dotnet-test.log'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $state.Test = Start-Process dotnet -PassThru -NoNewWindow -RedirectStandardOutput $testLog -RedirectStandardError "$testLog.err" -ArgumentList @(
        'test', "`"$(Join-Path $repo 'windows\Fondation.Core.Tests')`"", '--no-build', '--filter', 'DaemonE2E', '--logger', '"console;verbosity=detailed"')
    # Windows PowerShell 5.1 gives no ExitCode unless the handle was opened while the process ran.
    $null = $state.Test.Handle
    foreach ($k in $testVars.Keys) { Remove-Item "env:$k" -ErrorAction SilentlyContinue }
    $answered = @{}
    while (-not $state.Test.HasExited) {
        if ($clock.Elapsed.TotalMinutes -gt 20) { throw "[$Name] the test did not end within 20 min" }
        Approve-Pairing
        Save-Seen | Out-Null
        foreach ($step in @('stopped', 'restart')) {
            if (-not $answered[$step] -and (Test-Path (Join-Path $signals "$step.request"))) {
                $answered[$step] = $true
                if ($step -eq 'stopped') { Test-Stopped $signals } else { Restart-Daemon $signals }
            }
        }
        Start-Sleep -Milliseconds 300
    }
    $state.Test.WaitForExit()
    $state.Timings["$Name-test-ms"] = $clock.ElapsedMilliseconds
    $first = Join-Path $signals 'first-turn-ms'
    if (Test-Path $first) { $state.Timings["$Name-first-turn-ms"] = [int](Get-Content $first) }
    $programError = $null
    # Which program ran the turns: the process with the turn's arguments (stream-json), not a
    # version probe. npm pass: the package's own program (or node on its script) under the
    # prefix; else a claude.exe outside the run folder (the native install).
    $turns = @($state.Seen.Values | Where-Object { $_.Name -in @('claude.exe', 'node.exe') -and $_.CommandLine -and $_.CommandLine.Contains('stream-json') })
    foreach ($p in $turns | Sort-Object ExecutablePath -Unique) { Write-Step "[$Name] turn program: $($p.ExecutablePath)" }
    $under = { param($p, $dir) ($p.ExecutablePath -and $p.ExecutablePath.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase)) -or
        ($p.Name -eq 'node.exe' -and $p.CommandLine.Contains($dir)) }
    if ($Prefix) {
        if (@($turns | Where-Object { & $under $_ $Prefix }).Count -eq 0) { $programError = "[$Name] no turn ran a program of the npm package in $Prefix" }
        if (@($turns | Where-Object { -not (& $under $_ $Prefix) }).Count -gt 0) { $programError = "[$Name] a turn ran a program outside the npm package" }
    } elseif (@($turns | Where-Object { $_.Name -eq 'claude.exe' -and -not (& $under $_ $root) }).Count -eq 0) {
        $programError = "[$Name] no turn ran the native claude.exe"
    }
    $exit = $state.Test.ExitCode
    Get-Content $testLog -Encoding UTF8 | Where-Object { $_ -match '^\s*\d\d:\d\d:\d\d\.\d{3} |Passed|Failed|Skipped|Total' } | ForEach-Object { Write-Host "    $_" }
    if ($exit -ne 0 -or -not (Select-String -Path $testLog -Pattern 'Passed:\s+1' -Quiet)) {
        Get-Content $testLog -Encoding UTF8 -Tail 60 | ForEach-Object { Write-Host "    $_" }
        throw "[$Name] dotnet test failed ($exit), see $testLog"
    }
    if ($programError) { throw $programError }

    # The launcher stopped: the daemon and everything it started go with it.
    $state.Launcher.Kill()
    $state.Launcher.WaitForExit(15000) | Out-Null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $all = Get-Procs
        $alive = @($state.Seen.Values | Where-Object { $s = $_; $all | Where-Object { $_.ProcessId -eq $s.ProcessId -and $_.CreationDate -eq $s.CreationDate } })
        $alive += @($all | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) })
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    } while ($clock.Elapsed.TotalSeconds -lt 10)
    if ($alive.Count -gt 0) { throw "[$Name] still running after the launcher stopped: $(($alive | ForEach-Object { "$($_.Name) $($_.ProcessId)" }) -join ', ')" }
    Write-Step "[$Name] launcher stopped, no process of the run left ($($state.Seen.Count) seen during the run)"
    $state.Launcher = $null
    $state.DaemonPid = 0

}

$taskBefore = Test-Task
$claudeProjects = Join-Path $env:USERPROFILE '.claude\projects'
$total = [Diagnostics.Stopwatch]::StartNew()
try {
    if ($env:OS -ne 'Windows_NT') { throw 'Windows only' }
    Assert-SignedIn
    New-Item -ItemType Directory -Force $root | Out-Null
    Write-Step "run folder: $root"
    # Another antivirus may have replaced Defender: then there is no such status.
    $rtp = 'unknown'
    try { $rtp = (Get-MpComputerStatus).RealTimeProtectionEnabled } catch { $rtp = "unknown ($($_.Exception.Message))" }
    Write-Step "Defender real-time protection: $rtp; exclusion of the data folder: $([bool]$ExcludeData)"
    $programs = Build-Programs
    Build-Client
    if ($Install -in @('native', 'both')) {
        Invoke-Pass 'native' 'full' @() '' $programs
    }
    if ($Install -in @('npm', 'both')) {
        $npm = Install-NpmClaude
        # Found as a user without the native install finds it: no program path in the
        # provider, the prefix and node first in PATH, ~\.local\bin out of reach.
        Invoke-Pass 'npm' 'turn' @($npm.Prefix, $npm.Node) $npm.Prefix $programs
    }
    $state.Timings['total-ms'] = $total.ElapsedMilliseconds
    foreach ($k in $state.Timings.Keys) { Write-Step ("{0}: {1}" -f $k, $state.Timings[$k]) }
    if ($Summary) { $state.Timings | ConvertTo-Json | Set-Content -Path $Summary -Encoding UTF8 }
    Write-Step 'passes done'
} catch {
    Show-Failure
    throw
} finally {
    # Each step on its own: one that fails never keeps the next from running.
    function Invoke-Cleanup([string]$What, [scriptblock]$Block) {
        try { & $Block } catch { Write-Warning "cleanup, ${What}: $($_.Exception.Message)" }
    }
    Invoke-Cleanup 'variables' { foreach ($k in $state.EnvSet) { Remove-Item "env:$k" -ErrorAction SilentlyContinue } }
    Invoke-Cleanup 'the test' {
        if ($state.Test -and -not $state.Test.HasExited) {
            foreach ($p in Get-Descendants $state.Test.Id (Get-Procs)) { Stop-Seen $p }
            $state.Test.Kill()
        }
    }
    Invoke-Cleanup 'the launcher' { if ($state.Launcher -and -not $state.Launcher.HasExited) { $state.Launcher.Kill(); $state.Launcher.WaitForExit(15000) | Out-Null } }
    # Even when the launcher's job did not end them: every process seen that still runs, and
    # every program started from the run folder.
    Invoke-Cleanup 'the processes of the run' {
        $all = Get-Procs
        foreach ($p in $state.AllSeen.Values) { if (Test-Alive $p $all) { Stop-Seen $p } }
        foreach ($p in $all | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) }) { Stop-Seen $p }
    }
    Invoke-Cleanup 'the check of the processes of the run' {
        $all = Get-Procs
        $alive = @($state.AllSeen.Values | Where-Object { Test-Alive $_ $all })
        $alive += @($all | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) })
        foreach ($p in $alive | Sort-Object ProcessId -Unique) { $state.Late += "a process of the run still runs: $($p.Name) $($p.ProcessId) ($($p.ExecutablePath))" }
    }
    foreach ($x in $state.Exclusions) {
        Invoke-Cleanup "the Defender exclusion on $x" {
            Remove-MpPreference -ExclusionPath $x
            if (@((Get-MpPreference).ExclusionPath) -contains $x) { $state.Late += "the Defender exclusion on $x is still there" }
            else { Write-Step "Defender exclusion on $x removed" }
        }
    }
    $sessionDirs = @()
    Invoke-Cleanup 'Claude session folders' {
        if (Test-Path $claudeProjects) { $script:sessionDirs = @(Get-ChildItem $claudeProjects -Directory | Where-Object { $_.Name -like "*$runId*" }) }
    }
    # After a failure too: no file of the run, nor Claude's session folders of the run, holds the token.
    Invoke-Cleanup 'the token search' {
        if ($token) {
            $found = @()
            $unsearched = @()
            foreach ($dir in @(@($root) + @($script:sessionDirs | ForEach-Object { $_.FullName }))) {
                if (-not (Test-Path $dir)) { continue }
                $listErrors = @()
                $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue -ErrorVariable +listErrors)
                foreach ($err in $listErrors) { $unsearched += "$($err.TargetObject) (not listed: $($err.Exception.Message))" }
                foreach ($f in $files) {
                    try { if (Test-FileHolds $f.FullName $token) { $found += $f.FullName } }
                    catch { $unsearched += "$($f.FullName) ($($_.Exception.Message))" }
                }
            }
            $answer = 'no'
            if ($found.Count -gt 0) { $answer = 'yes'; $state.Late += "the sign-in token is in $($found.Count) file(s) of the run" }
            foreach ($u in $unsearched) { $state.Late += "not searched for the sign-in token: $u" }
            if ($unsearched.Count -gt 0) { $answer += " ($($unsearched.Count) not searched)" }
            Write-Step "sign-in token found in a file of the run: $answer"
        }
    }
    Invoke-Cleanup '~\.claude.json' {
        $claudeJson = Join-Path $env:USERPROFILE '.claude.json'
        if ((Test-Path $claudeJson) -and (Select-String -Path $claudeJson -SimpleMatch $runId -Quiet)) {
            $state.Late += "$claudeJson names this run's folder ($runId); remove those entries by hand"
        }
    }
    Invoke-Cleanup 'Claude session folders' {
        foreach ($d in $script:sessionDirs) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $d.FullName) { $state.Late += "Claude's session folder of the run is still there: $($d.FullName)" }
        }
    }
    Invoke-Cleanup 'the run folder' {
        for ($i = 0; $i -lt 10 -and (Test-Path $root); $i++) {
            Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
            if (Test-Path $root) { Start-Sleep -Milliseconds 500 }
        }
        if (Test-Path $root) { $state.Late += "could not remove $root" }
    }
    Invoke-Cleanup 'the scheduled task' { if ((Test-Task) -ne $taskBefore) { $state.Late += "the scheduled task $taskName changed during the run" } }
    foreach ($l in $state.Late) { Write-Warning $l }
    $http.Dispose()
}
if ($state.Late.Count -gt 0) { Write-Host 'FAIL: the cleanup found a problem (see above)'; exit 1 }
# Reached only when nothing threw: the last native command (schtasks /Query, which answers 1
# when no task is there) must not become the exit code of the script.
Write-Step 'PASS'
exit 0
