# Provisionnement idempotent de fondev-win (Windows 11 Pro), lance par `az vm run-command` (compte SYSTEM).
# Voie directe (sans winget, peu fiable sous SYSTEM) : installeurs officiels telecharges puis lances en mode silencieux.
# La cle Tailscale n'est jamais dans ce texte : elle arrive par le parametre protege TS_AUTHKEY (facultatif, argument nomme ou variable d'environnement).
param([string]$TS_AUTHKEY)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$work = 'C:\fondev-provision'
New-Item -ItemType Directory -Force -Path $work | Out-Null
$rustupHome = 'C:\Rust\rustup'
$cargoHome = 'C:\Rust\cargo'
$dotnetDir = 'C:\Program Files\dotnet'

function Log($m) { Write-Host ("provision-windows: " + $m) }

function Get-File($url, $name) {
    $dest = Join-Path $work $name
    if (Test-Path $dest) { Remove-Item $dest -Force }
    for ($i = 1; $i -le 4; $i++) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $dest -Headers @{ 'User-Agent' = 'fondev-provision' }
            return $dest
        } catch {
            if ($i -eq 4) { throw }
            Start-Sleep -Seconds (5 * $i)
        }
    }
}

# Lance un executable, attend, renvoie le code de sortie (evite les erreurs stderr de PowerShell 5.1).
function Run($file, $argList, $okCodes = @(0)) {
    $p = Start-Process -FilePath $file -ArgumentList $argList -Wait -PassThru -NoNewWindow
    if ($okCodes -notcontains $p.ExitCode) { throw "$file a termine avec le code $($p.ExitCode)" }
    return $p.ExitCode
}

function Add-MachinePath($dir) {
    $cur = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if (($cur -split ';') -notcontains $dir) {
        [Environment]::SetEnvironmentVariable('Path', ($cur.TrimEnd(';') + ';' + $dir), 'Machine')
    }
    if (($env:Path -split ';') -notcontains $dir) { $env:Path = $env:Path + ';' + $dir }
}

function Get-GitHubAsset($repo, $pattern) {
    $rel = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$repo/releases/latest" -Headers @{ 'User-Agent' = 'fondev-provision' }
    $a = $rel.assets | Where-Object { $_.name -match $pattern } | Select-Object -First 1
    if (-not $a) { throw "aucun asset $pattern dans $repo" }
    return $a
}

# 0. Disque : etendre C: a tout l'espace libre du disque.
$max = (Get-PartitionSupportedSize -DriveLetter C).SizeMax
$cur = (Get-Partition -DriveLetter C).Size
if ($cur -lt $max) {
    Resize-Partition -DriveLetter C -Size $max
    Log "C: etendu a $([math]::Round($max / 1GB)) Go"
} else {
    Log "C: deja a la taille maximale ($([math]::Round($cur / 1GB)) Go)"
}

# 1. Visual Studio 2022 Build Tools (editeur de liens MSVC et SDK Windows 11), avant Rust.
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsPath = ''
if (Test-Path $vswhere) {
    $vsPath = (& $vswhere -products '*' -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath) | Out-String
    $vsPath = $vsPath.Trim()
}
if (-not $vsPath) {
    Log 'installation de VS Build Tools'
    $f = Get-File 'https://aka.ms/vs/17/release/vs_BuildTools.exe' 'vs_BuildTools.exe'
    $code = Run $f '--quiet --wait --norestart --nocache --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.Windows11SDK.26100 --includeRecommended' @(0, 3010)
    if ($code -eq 3010) { Log 'redemarrage requis par VS Build Tools (az vm restart puis relancer)' }
} else {
    Log "VS Build Tools deja present ($vsPath)"
}

# 2. Git.
if (-not (Test-Path 'C:\Program Files\Git\cmd\git.exe')) {
    Log 'installation de Git'
    $a = Get-GitHubAsset 'git-for-windows/git' '^Git-.*-64-bit\.exe$'
    $f = Get-File $a.browser_download_url 'git-setup.exe'
    Run $f '/VERYSILENT /NORESTART /NOCANCEL /SP- /SUPPRESSMSGBOXES' | Out-Null
} else { Log 'Git deja present' }
Add-MachinePath 'C:\Program Files\Git\cmd'

# 3. GitHub CLI.
if (-not (Test-Path 'C:\Program Files\GitHub CLI\gh.exe')) {
    Log 'installation de gh'
    $a = Get-GitHubAsset 'cli/cli' 'windows_amd64\.msi$'
    $f = Get-File $a.browser_download_url 'gh.msi'
    Run 'msiexec.exe' "/i `"$f`" /qn /norestart" @(0, 3010) | Out-Null
} else { Log 'gh deja present' }
Add-MachinePath 'C:\Program Files\GitHub CLI'

# 4. Rust (rustup machine-wide, utilisable par fondev et SYSTEM).
[Environment]::SetEnvironmentVariable('RUSTUP_HOME', $rustupHome, 'Machine')
[Environment]::SetEnvironmentVariable('CARGO_HOME', $cargoHome, 'Machine')
$env:RUSTUP_HOME = $rustupHome
$env:CARGO_HOME = $cargoHome
if (-not (Test-Path "$cargoHome\bin\rustup.exe")) {
    Log 'installation de Rust (rustup)'
    $f = Get-File 'https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe' 'rustup-init.exe'
    Run $f '-y --default-toolchain stable --default-host x86_64-pc-windows-msvc --no-modify-path' | Out-Null
} else { Log 'rustup deja present' }
Add-MachinePath "$cargoHome\bin"
Run "$cargoHome\bin\rustup.exe" 'target add x86_64-pc-windows-msvc' | Out-Null

# 5. .NET 9 SDK (script officiel, chemin machine).
$hasDotnet = $false
if (Test-Path "$dotnetDir\dotnet.exe") {
    $sdks = & "$dotnetDir\dotnet.exe" --list-sdks | Out-String
    $hasDotnet = $sdks -match '(?m)^9\.'
}
if (-not $hasDotnet) {
    Log 'installation de .NET 9'
    $f = Get-File 'https://dot.net/v1/dotnet-install.ps1' 'dotnet-install.ps1'
    & $f -Channel 9.0 -InstallDir $dotnetDir -NoPath
} else { Log '.NET 9 deja present' }
[Environment]::SetEnvironmentVariable('DOTNET_ROOT', $dotnetDir, 'Machine')
Add-MachinePath $dotnetDir

# 6. Tailscale.
if (-not (Test-Path 'C:\Program Files\Tailscale\tailscale.exe')) {
    Log 'installation de Tailscale'
    $f = Get-File 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi' 'tailscale.msi'
    Run 'msiexec.exe' "/i `"$f`" /qn /norestart" @(0, 3010) | Out-Null
} else { Log 'Tailscale deja present' }
Add-MachinePath 'C:\Program Files\Tailscale'
Set-Service -Name Tailscale -StartupType Automatic
Start-Service -Name Tailscale
$key = if ($TS_AUTHKEY) { $TS_AUTHKEY } else { $env:TS_AUTHKEY }
if ($key) {
    Log 'cle Tailscale fournie'
    $ts = 'C:\Program Files\Tailscale\tailscale.exe'
    $state = ''
    for ($i = 1; $i -le 10; $i++) {
        try { $state = (& $ts status --json 2>$null | Out-String | ConvertFrom-Json).BackendState } catch { $state = '' }
        if ($state -and $state -ne 'Starting') { break }
        Start-Sleep -Seconds 3
    }
    Log "etat Tailscale : $state"
    if ($state -ne 'Running') {
        Run $ts "up --authkey=$key --hostname=fondev-win --unattended" | Out-Null
    } else { Log 'Tailscale deja connecte' }
} else {
    Log 'aucune cle Tailscale : tailscale up non lance'
}

# 7. OpenSSH Server (demarrage automatique).
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if ($cap.State -ne 'Installed') {
    Log 'installation de OpenSSH.Server'
    Add-WindowsCapability -Online -Name $cap.Name | Out-Null
} else { Log 'OpenSSH.Server deja present' }
Set-Service -Name sshd -StartupType Automatic
Start-Service -Name sshd

# 8. Resume.
Log ('cargo: ' + (& "$cargoHome\bin\cargo.exe" --version | Out-String).Trim())
Log ('targets: ' + ((& "$cargoHome\bin\rustup.exe" target list --installed) | Out-String).Trim())
Log ('dotnet: ' + (& "$dotnetDir\dotnet.exe" --version | Out-String).Trim())
Log ('sshd: ' + (Get-Service sshd).Status)
Log 'ok'
