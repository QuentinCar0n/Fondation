<#
.SYNOPSIS
Builds the Windows app from the command line: Rust core and daemon, C# bindings, app, tests.

.DESCRIPTION
1. cargo build of fondation-client-core (the dll of the app), fondationd and its launcher;
2. the C# bindings of the core, with uniffi-bindgen-cs (installed when it is absent);
3. the solution windows\Fondation.sln;
4. its tests (the UI tests are skipped without a desktop: scripts\windows\ui-test.ps1 runs them);
5. the app with all it needs, ready to start or to copy, in windows\artifacts\app.

Needs the Rust toolchain, the .NET 9 SDK and Git (for the first install of uniffi-bindgen-cs).
Windows PowerShell 5.1 or PowerShell 7.

.PARAMETER Configuration
Debug (default) or Release. Rust follows: its debug or its release profile.

.PARAMETER Clean
Removes the C# output (bin, obj, bindings, artifacts) first. The Rust output stays.
#>
[CmdletBinding()]
param([ValidateSet('Debug', 'Release')][string]$Configuration = 'Debug', [switch]$Clean, [switch]$SkipTests)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$windows = Join-Path $repo 'windows'
$clock = [Diagnostics.Stopwatch]::StartNew()

function Invoke-Checked([string]$What, [scriptblock]$Block) {
    Write-Host ("[{0:mm\:ss}] {1}" -f $clock.Elapsed, $What)
    # Windows PowerShell 5.1 turns native stderr into errors: the exit code is the only signal.
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    & $Block | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$What failed with exit code $LASTEXITCODE" }
}

Push-Location $repo
try {
    $generated = Join-Path $windows 'Fondation.Core\Generated'
    $artifacts = Join-Path $windows 'artifacts'
    if ($Clean) {
        Get-ChildItem $windows -Directory | ForEach-Object { "$($_.FullName)\bin", "$($_.FullName)\obj" } |
            Where-Object { Test-Path $_ } | Remove-Item -Recurse -Force
        foreach ($d in $generated, $artifacts) { if (Test-Path $d) { Remove-Item $d -Recurse -Force } }
    }

    $rust = 'debug'
    $cargo = @('build', '--locked', '-p', 'fondation-client-core', '-p', 'fondationd', '-p', 'fondationd-launcher')
    if ($Configuration -eq 'Release') { $rust = 'release'; $cargo += '--release' }
    Invoke-Checked 'Rust: core, daemon, launcher' { cargo @cargo }
    $target = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { Join-Path $repo 'target' }
    $rustOut = Join-Path $target $rust

    $version = ''
    if (Get-Command uniffi-bindgen-cs -ErrorAction SilentlyContinue) {
        $ErrorActionPreference = 'Continue'
        $version = (& uniffi-bindgen-cs --version 2>&1 | Out-String)
        $ErrorActionPreference = 'Stop'
    }
    # The version of scripts/client-core/windows-smoke.ps1.
    if ($version -notmatch '0\.9\.2') {
        Invoke-Checked 'uniffi-bindgen-cs' { cargo install uniffi-bindgen-cs --git https://github.com/NordSecurity/uniffi-bindgen-cs --tag 'v0.9.2+v0.28.3' --locked --force }
    }
    if (Test-Path $generated) { Remove-Item $generated -Recurse -Force }
    New-Item -ItemType Directory -Force $generated | Out-Null
    Invoke-Checked 'C# bindings' { uniffi-bindgen-cs --library (Join-Path $rustOut 'fondation_client_core.dll') --out-dir $generated }

    $props = @("-p:CoreProfile=$rust", "-p:DaemonDir=$rustOut", '-nologo')
    $solution = Join-Path $windows 'Fondation.sln'
    Invoke-Checked 'dotnet build' { dotnet build $solution -c $Configuration @props -v minimal }
    if (-not $SkipTests) {
        Invoke-Checked 'dotnet test' { dotnet test $solution -c $Configuration --no-build -nologo }
    }

    $app = Join-Path $artifacts 'app'
    if (Test-Path $app) { Remove-Item $app -Recurse -Force }
    $built = Join-Path $windows "Fondation.App\bin\x64\$Configuration\net9.0-windows10.0.22621.0\win-x64"
    if (-not (Test-Path $built)) { $built = Join-Path $windows "Fondation.App\bin\$Configuration\net9.0-windows10.0.22621.0\win-x64" }
    New-Item -ItemType Directory -Force $artifacts | Out-Null
    Copy-Item $built $app -Recurse
    Write-Host ("[{0:mm\:ss}] done: {1}\Fondation.exe" -f $clock.Elapsed, $app)
} finally { Pop-Location }
exit 0
