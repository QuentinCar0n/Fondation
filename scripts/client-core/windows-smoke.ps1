# Builds fondation-client-core, generates the C# bindings and runs the xUnit smoke test.
# Run from anywhere on Windows (PowerShell 5.1 or 7): no Git Bash needed.
# Needs: rustup, dotnet 9 SDK, uniffi-bindgen-cs (installed here when absent).
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $repo

function Invoke-Checked([scriptblock]$Block) {
    # Windows PowerShell 5.1 turns native stderr into errors: the exit code is the only signal.
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    & $Block
    if ($LASTEXITCODE -ne 0) { throw "command failed with exit code ${LASTEXITCODE}: $Block" }
}

$bindgenOk = $false
if (Get-Command uniffi-bindgen-cs -ErrorAction SilentlyContinue) {
    $ErrorActionPreference = 'Continue'
    $ver = (& uniffi-bindgen-cs --version 2>&1 | Out-String)
    $ErrorActionPreference = 'Stop'
    $bindgenOk = $ver -match '0\.9\.2'
}
if (-not $bindgenOk) {
    Invoke-Checked { cargo install uniffi-bindgen-cs --git https://github.com/NordSecurity/uniffi-bindgen-cs --tag 'v0.9.2+v0.28.3' --locked --force }
}

Invoke-Checked { cargo build -p fondation-client-core }

$targetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { Join-Path $repo 'target' }
$lib = Join-Path $targetDir 'debug\fondation_client_core.dll'
if (-not (Test-Path $lib)) { throw "library not found: $lib" }

$out = Join-Path $repo 'windows\Fondation.Core\Generated'
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force $out | Out-Null
Invoke-Checked { uniffi-bindgen-cs --library $lib --out-dir $out }

Invoke-Checked { dotnet test (Join-Path $repo 'windows\Fondation.Core.Tests') }
