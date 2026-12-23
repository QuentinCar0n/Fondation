<#
.SYNOPSIS
Runs the UI tests of the Windows app in a real desktop session, and keeps their screenshots.

.DESCRIPTION
Takes what scripts/windows/build-app.ps1 built (run it first, or give -Build), and runs
windows/Fondation.App.UiTests through scripts/windows/ui-session.ps1: a throwaway account, the app and
its own fondationd, nothing kept. The screenshots and output.txt are in -Out.

Needs an administrator or SYSTEM and nobody signed in (see ui-session.ps1).

.PARAMETER Out
Folder of the screenshots. Default: windows\artifacts\ui.

.PARAMETER Filter
A test filter of dotnet test, for one test.
#>
[CmdletBinding()]
param([string]$Out, [string]$Filter, [switch]$Build, [ValidateSet('Debug', 'Release')][string]$Configuration = 'Debug')
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $Out) { $Out = Join-Path $repo 'windows\artifacts\ui' }
if ($Build) {
    & (Join-Path $PSScriptRoot 'build-app.ps1') -Configuration $Configuration
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
$app = Join-Path $repo 'windows\artifacts\app'
$tests = Join-Path $repo "windows\Fondation.App.UiTests\bin\$Configuration\net9.0-windows"
foreach ($f in "$app\Fondation.exe", "$app\fondationd.exe", "$app\fondationd-launcher.exe", "$tests\Fondation.App.UiTests.dll") {
    if (-not (Test-Path $f)) { throw "$f is missing: run scripts\windows\build-app.ps1" }
}
$select = if ($Filter) { " --filter '$($Filter.Replace("'", "''"))'" } else { '' }
$command = @"
`$env:FONDATION_UI_APP = "`$env:FONDATION_UI_RUN\app\Fondation.exe"
dotnet test .\net9.0-windows\Fondation.App.UiTests.dll --logger 'console;verbosity=detailed'$select
`$code = `$LASTEXITCODE
`$log = "`$env:LOCALAPPDATA\Fondation\app\app.log"
if (`$code -ne 0 -and (Test-Path `$log)) { '--- app.log'; Get-Content `$log -Tail 60 }
exit `$code
"@
# One of the tests installs the logon task and removes it. When it was cut, the task is ended here:
# its account is gone. A task that was there before is not touched (the test then fails on it).
function Get-LogonTask { Get-ScheduledTask -TaskPath "\Fondation\" -TaskName "fondationd" -ErrorAction SilentlyContinue }
$had = [bool](Get-LogonTask)
& (Join-Path $PSScriptRoot 'ui-session.ps1') -Command $command -Copy $app, $tests -Out $Out -Variables @{ DOTNET_NOLOGO = '1'; DOTNET_CLI_TELEMETRY_OPTOUT = '1' }
$code = $LASTEXITCODE
if (-not $had -and (Get-LogonTask)) { Get-LogonTask | Unregister-ScheduledTask -Confirm:$false; Write-Warning "the logon task of the test was still there: removed" }
exit $code
