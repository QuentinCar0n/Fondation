<#
.SYNOPSIS
End-to-end run of the release fondationd on Windows with real Claude Code turns.

.DESCRIPTION
Builds the release zip (scripts/release/build-daemon.sh windows), unpacks it in a throwaway
folder whose path holds a space and an accent, and starts fondationd-launcher.exe the way the
logon task does (up --data-dir "<dir>" --port <free port>), in the environment of a plain user
session: no HOME, CLAUDECODE, CLAUDE_CODE_* (except CLAUDE_CODE_OAUTH_TOKEN),
NoDefaultCurrentDirectoryInExePath, nor Git's usr\bin in PATH.

For each way of installing Claude Code (the native claude.exe found on this PC, and the npm
package installed in a throwaway prefix with the current Node LTS from nodejs.org, its SHA-256
checked), it makes a pairing link (GET /api/pair/scoped), runs
`dotnet test --filter DaemonE2E` on windows/Fondation.Core.Tests with FONDATION_E2E_PAIR_LINK,
approves the pairing request (/api/pair/requests/{id}/approve), and answers the test's steps:
after a stopped turn, no claude, node, cmd or powershell process under the daemon within 10 s;
the daemon killed by its process id and started again by the launcher. The native pass runs
the full scenario, the npm pass one turn. At the end the launcher is stopped and no process of
the run may remain; no log of the run may hold the sign-in token.

Everything is removed in the finally block: the folder, the Defender exclusion (-ExcludeData),
Claude Code's session folders of the run (~\.claude\projects). No scheduled task is created.
Kills only by process id. Runs in Windows PowerShell 5.1 and in PowerShell 7. Not run in CI.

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
    Launcher = $null; DaemonPid = 0; Base = ''; ApiToken = ''; Test = $null
    Exclusions = @(); EnvSet = @(); Timings = [ordered]@{}; Seen = @{}; Data = ''; Pass = ''
}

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

function Stop-ById([int]$Id) {
    if ($Id -le 0) { return }
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if ($p) { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit(10000) | Out-Null }
}

# The environment of a plain user session, with $PathFirst put first in PATH.
function Get-UserEnv([string[]]$PathFirst) {
    $vars = @{}
    foreach ($item in [Environment]::GetEnvironmentVariables().GetEnumerator()) { $vars[[string]$item.Key] = [string]$item.Value }
    foreach ($k in @($vars.Keys)) {
        $drop = $k -in @('HOME', 'CLAUDECODE', 'CLAUDE_PID', 'NoDefaultCurrentDirectoryInExePath') -or
            ($k -like 'CLAUDE_CODE_*' -and $k -ne 'CLAUDE_CODE_OAUTH_TOKEN') -or $k -like 'FONDATION_*'
        if ($drop) { $vars.Remove($k) }
    }
    $gitUsr = (Join-Path (Split-Path (Split-Path (Get-Command git.exe).Source)) 'usr\bin').TrimEnd('\')
    $kept = @($vars['Path'] -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ne $gitUsr })
    $vars['Path'] = (@($PathFirst) + $kept) -join ';'
    if ($token) { $vars['CLAUDE_CODE_OAUTH_TOKEN'] = $token }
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
        $bash = Join-Path (Split-Path (Split-Path (Get-Command git.exe).Source)) 'bin\bash.exe'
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
        if (-not $state.Seen.ContainsKey($key)) { $state.Seen[$key] = $p }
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

# After the stopped turn: no agent process left under the daemon within 10 s.
function Test-Stopped([string]$Signals) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $left = @(Get-Descendants $state.DaemonPid (Save-Seen) | Where-Object { $_.Name -in $agentNames })
        if ($left.Count -eq 0) { return Write-Answer $Signals 'stopped' $true "no agent process left after $($clock.ElapsedMilliseconds) ms" }
        Start-Sleep -Milliseconds 250
    } while ($clock.Elapsed.TotalSeconds -lt 10)
    Write-Answer $Signals 'stopped' $false ('still running after 10 s: ' + (($left | ForEach-Object { "$($_.Name) $($_.ProcessId)" }) -join ', '))
}

# The daemon killed by its process id; the launcher starts it again.
function Restart-Daemon([string]$Signals) {
    $old = $state.DaemonPid
    Stop-Process -Id $old -Force
    (Get-Process -Id $old -ErrorAction SilentlyContinue) | ForEach-Object { $_.WaitForExit(10000) | Out-Null }
    try {
        $ms = Wait-Daemon $old 90
        Write-Answer $Signals 'restart' $true "daemon $old killed, $($state.DaemonPid) up again through launcher $($state.Launcher.Id) in $ms ms"
    } catch {
        Write-Answer $Signals 'restart' $false "$_"
    }
}

function Invoke-Pass([string]$Name, [string]$Scenario, [string[]]$PathFirst, [string]$ClaudeBinary, [string]$Programs) {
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
    $vars = Get-UserEnv $PathFirst
    # The arguments `fondationd service install` writes in the logon task (service_args).
    $launcherExe = Join-Path $Programs 'fondationd-launcher.exe'
    $state.Launcher = [Diagnostics.Process]::Start((New-StartInfo $launcherExe "up --data-dir `"$data`" --port $port" $vars $data))
    Write-Step "[$Name] launcher $($state.Launcher.Id) started on port $port"
    $state.Timings["$Name-start-ms"] = Wait-Daemon 0 120
    Write-Step "[$Name] daemon $($state.DaemonPid) answers after $($state.Timings["$Name-start-ms"]) ms"
    $state.ApiToken = ([IO.File]::ReadAllText((Join-Path $data 'api-token'))).Trim()

    if ($ClaudeBinary) {
        $cfg = @(Invoke-Api GET '/api/providers/configs') | Where-Object { $_.driver_kind -eq 'claude' } | Select-Object -First 1
        if (-not $cfg) { throw 'no Claude provider config' }
        $cfg.binary_path = $ClaudeBinary
        Invoke-Api POST '/api/providers' $cfg | Out-Null
        Write-Step "[$Name] Claude provider $($cfg.instance_id) set to $ClaudeBinary"
    }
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
    # Which program ran the turns: the npm package's own program (or node on its script)
    # under the prefix, else the native claude.exe.
    $ran = @($state.Seen.Values | Where-Object { $_.Name -in @('claude.exe', 'node.exe') })
    foreach ($p in $ran | Sort-Object ExecutablePath -Unique) { Write-Step "[$Name] agent program: $($p.ExecutablePath)" }
    $underPrefix = { param($p, $prefix) ($p.ExecutablePath -and $p.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) -or
        ($p.Name -eq 'node.exe' -and $p.CommandLine -and $p.CommandLine.Contains($prefix)) }
    if ($ClaudeBinary) {
        $prefix = Split-Path $ClaudeBinary
        $npmRan = @($ran | Where-Object { & $underPrefix $_ $prefix })
        if ($npmRan.Count -eq 0) { $programError = "[$Name] no program of the npm package in $prefix ran" }
    } elseif (@($ran | Where-Object { $_.Name -eq 'claude.exe' }).Count -eq 0) {
        $programError = "[$Name] no claude.exe ran under the daemon"
    }
    $exit = $state.Test.ExitCode
    Get-Content $testLog -Encoding UTF8 | Where-Object { $_ -match '^\s*\d\d:\d\d:\d\d\.\d{3} |Passed|Failed|Skipped|Total' } | ForEach-Object { Write-Host "    $_" }
    if ($exit -ne 0 -or -not (Select-String -Path $testLog -Pattern 'Passed:\s+1' -Quiet)) {
        Get-Content $testLog -Encoding UTF8 -Tail 60 | ForEach-Object { Write-Host "    $_" }
        throw "[$Name] dotnet test failed ($exit), see $testLog"
    }
    if ($programError) { throw $programError }

    # The launcher stopped: the daemon and everything it started go with it.
    Stop-Process -Id $state.Launcher.Id -Force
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

    if ($token) {
        $found = $false
        foreach ($f in Get-ChildItem $pass -Recurse -File) {
            if ([IO.File]::ReadAllText($f.FullName).Contains($token)) { $found = $true; break }
        }
        $answer = 'no'
        if ($found) { $answer = 'yes' }
        Write-Step "[$Name] sign-in token found in a file of the run: $answer"
        if ($found) { throw "[$Name] a file of the run holds the sign-in token" }
    }
}

$taskBefore = Test-Task
$claudeProjects = Join-Path $env:USERPROFILE '.claude\projects'
$total = [Diagnostics.Stopwatch]::StartNew()
try {
    if ($env:OS -ne 'Windows_NT') { throw 'Windows only' }
    Assert-SignedIn
    New-Item -ItemType Directory -Force $root | Out-Null
    Write-Step "run folder: $root"
    $rtp = (Get-MpComputerStatus).RealTimeProtectionEnabled
    Write-Step "Defender real-time protection: $rtp; exclusion of the data folder: $([bool]$ExcludeData)"
    $programs = Build-Programs
    Build-Client
    if ($Install -in @('native', 'both')) {
        Invoke-Pass 'native' 'full' @() '' $programs
    }
    if ($Install -in @('npm', 'both')) {
        $npm = Install-NpmClaude
        if (Test-Path (Join-Path $npm.Prefix 'claude.exe')) { Write-Step 'the npm package installed a claude.exe' }
        # An .exe in any folder of the search wins over a .cmd (the daemon's rule), so the native
        # claude.exe in ~\.local\bin would run; the provider is pointed at the npm shim, which
        # names the package's own program (or node on its script, for older packages).
        Invoke-Pass 'npm' 'turn' @($npm.Prefix, $npm.Node) $npm.Shim $programs
    }
    $claudeJson = Join-Path $env:USERPROFILE '.claude.json'
    if ((Test-Path $claudeJson) -and (Select-String -Path $claudeJson -SimpleMatch $runId -Quiet)) {
        throw "$claudeJson names this run's folder ($runId); remove those entries by hand"
    }
    $state.Timings['total-ms'] = $total.ElapsedMilliseconds
    foreach ($k in $state.Timings.Keys) { Write-Step ("{0}: {1}" -f $k, $state.Timings[$k]) }
    if ($Summary) { $state.Timings | ConvertTo-Json | Set-Content -Path $Summary -Encoding UTF8 }
    Write-Step 'PASS'
} catch {
    Show-Failure
    throw
} finally {
    foreach ($k in $state.EnvSet) { Remove-Item "env:$k" -ErrorAction SilentlyContinue }
    if ($state.Test -and -not $state.Test.HasExited) {
        foreach ($p in Get-Descendants $state.Test.Id (Get-Procs)) { Stop-ById $p.ProcessId }
        Stop-ById $state.Test.Id
    }
    if ($state.Launcher) { Stop-ById $state.Launcher.Id }
    foreach ($x in $state.Exclusions) {
        Remove-MpPreference -ExclusionPath $x
        if (@((Get-MpPreference).ExclusionPath) -contains $x) { Write-Warning "the Defender exclusion on $x is still there" }
        else { Write-Step "Defender exclusion on $x removed" }
    }
    if (Test-Path $claudeProjects) {
        Get-ChildItem $claudeProjects -Directory | Where-Object { $_.Name -like "*$runId*" } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }
    for ($i = 0; $i -lt 10 -and (Test-Path $root); $i++) {
        Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
        if (Test-Path $root) { Start-Sleep -Milliseconds 500 }
    }
    if (Test-Path $root) { Write-Warning "could not remove $root" }
    if ((Test-Task) -ne $taskBefore) { Write-Warning "the scheduled task $taskName changed during the run" }
    $http.Dispose()
}
# Reached only when nothing threw: the last native command (schtasks /Query, which answers 1
# when no task is there) must not become the exit code of the script.
exit 0
