<#
.SYNOPSIS
    Installs missing Windows prerequisites (Git, uv, Ollama, Docker Desktop) via winget,
    refreshes PATH, configures Ollama User env vars (preserving existing OLLAMA_MODELS),
    and checkpoints install-state.json if a reboot or Docker Desktop Terms acceptance is needed.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Prereqs.ps1 -RootDir C:\AI -CheckOnly
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RootDir,

    [string]$ProbeJson = "",

    [string]$Tier = "T3",

    [int]$OllamaContextLength = 16384,

    [int]$OllamaMaxLoadedModels = 2,

    [switch]$ForceMoveOllamaModels,

    [switch]$CheckOnly,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force
Update-SessionPath

# Auto-load probe.json defaults when provided or present in RootDir
$probePath = if (-not [string]::IsNullOrWhiteSpace($ProbeJson)) { $ProbeJson } else { Join-Path $RootDir "probe.json" }
if (Test-Path -LiteralPath $probePath) {
    try {
        $probe = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($probe.recommendation) {
            if (-not $PSBoundParameters.ContainsKey("Tier") -and $probe.recommendation.tier) { $Tier = [string]$probe.recommendation.tier }
            if (-not $PSBoundParameters.ContainsKey("OllamaContextLength") -and $probe.recommendation.ollama_context_length) { $OllamaContextLength = [int]$probe.recommendation.ollama_context_length }
            if (-not $PSBoundParameters.ContainsKey("OllamaMaxLoadedModels") -and $probe.recommendation.ollama_max_loaded_models) { $OllamaMaxLoadedModels = [int]$probe.recommendation.ollama_max_loaded_models }
        }
    } catch {}
}

$cpu = try { Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1 } catch { $null }
$cs = try { Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { $null }
if ($null -eq $cpu -and $null -eq $cs) {
    Write-Host "[WARN] WMI/CIM unavailable in this shell; skipping BIOS virtualization precheck." -ForegroundColor Yellow
} else {
    $vtEnabled = if ($cpu) { [bool]$cpu.VirtualizationFirmwareEnabled } else { $false }
    $hypPresent = if ($cs) { [bool]$cs.HypervisorPresent } else { $false }
    if (-not $vtEnabled -and -not $hypPresent) {
        Write-Host "[ERROR] CPU virtualization (Intel VT-x / AMD SVM) appears disabled in BIOS/UEFI. Enable it, reboot, and re-run." -ForegroundColor Red
        if (-not $CheckOnly -and -not $DryRun) {
            Set-InstallState -RootDir $RootDir -Stage "blocked_virtualization" -Data @{}
        }
        exit 2
    }
}

# Check WSL2 enablement (wsl.exe stub exists on clean Windows 11 even when WSL2 is not enabled)
$wslReady = $false
if (Get-Command wsl -ErrorAction SilentlyContinue) {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & wsl --status *> $null
        $wslReady = ($LASTEXITCODE -eq 0)
    } catch {
        $wslReady = $false
    } finally {
        $ErrorActionPreference = $prevEap
    }
}
if (-not $wslReady) {
    Write-Host "[ACTION REQUIRED] WSL2 is not enabled yet (wsl --status failed). Run 'wsl --install --no-distribution' in an Administrator PowerShell, reboot Windows, then resume installation." -ForegroundColor Yellow
    if (-not $CheckOnly -and -not $DryRun) {
        Set-InstallState -RootDir $RootDir -Stage "awaiting_wsl_install" -Data @{ tier = $Tier }
        exit 3
    }
}

$packages = @(
    @{ Cmd = "git";    Id = "Git.Git";              Name = "Git for Windows"; StdExe = (Join-Path $env:ProgramFiles "Git\cmd\git.exe") },
    @{ Cmd = "uv";     Id = "astral-sh.uv";         Name = "uv";              StdExe = (Join-Path $env:USERPROFILE ".local\bin\uv.exe") },
    @{ Cmd = "ollama"; Id = "Ollama.Ollama";        Name = "Ollama";          StdExe = (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe") },
    @{ Cmd = "docker"; Id = "Docker.DockerDesktop"; Name = "Docker Desktop";  StdExe = (Join-Path $env:ProgramFiles "Docker\Docker\resources\bin\docker.exe") }
)

# Refresh PATH and probe standard install directories before scanning for missing packages
Update-SessionPath
foreach ($pkg in $packages) {
    if (-not (Get-Command $pkg.Cmd -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $pkg.StdExe)) {
        $dir = Split-Path -Parent $pkg.StdExe
        $env:Path = "$dir;$env:Path"
    }
}

$missing = New-Object System.Collections.Generic.List[object]
foreach ($pkg in $packages) {
    if (-not (Get-Command $pkg.Cmd -ErrorAction SilentlyContinue)) {
        $missing.Add($pkg)
    }
}

if ($CheckOnly) {
    if ($missing.Count -eq 0) {
        Write-Host "[OK] All prerequisites installed (git, uv, ollama, docker)." -ForegroundColor Green
    } else {
        Write-Host "[INFO] Missing prerequisites: $(($missing | ForEach-Object { $_.Name }) -join ', ')" -ForegroundColor Yellow
    }
    exit 0
}

$installedDockerNow = $false
foreach ($pkg in $missing) {
    if ($DryRun) {
        Write-Host "[DRY-RUN] winget install --id $($pkg.Id) --exact --accept-package-agreements --accept-source-agreements" -ForegroundColor DarkCyan
        continue
    }
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw "winget is unavailable; install $($pkg.Name) manually and re-run."
    }
    Write-Host "[INSTALL] Installing $($pkg.Name) ($($pkg.Id))..." -ForegroundColor Yellow
    & winget install --id $pkg.Id --exact --accept-package-agreements --accept-source-agreements
    if ($LASTEXITCODE -eq -1978335189) {
        Write-Host "[OK]   $($pkg.Name) is already installed (winget code -1978335189)." -ForegroundColor Green
    } elseif ($LASTEXITCODE -ne 0) {
        throw "winget install failed for $($pkg.Id) (exit $LASTEXITCODE)."
    }
    if ($pkg.Cmd -eq "docker" -and $LASTEXITCODE -eq 0) { $installedDockerNow = $true }
    Update-SessionPath
}

if ($DryRun) {
    Write-Host "[DRY-RUN] Prerequisites check complete (OLLAMA_HOST is not modified during prerequisite installation)." -ForegroundColor DarkCyan
    exit 0
}

# Record installed Ollama and Docker versions (never touch OLLAMA_HOST before firewall rules exist)
$installedVersions = @{}
if (Get-Command ollama -ErrorAction SilentlyContinue) {
    $olVer = ((& ollama --version 2>&1) | Select-Object -First 1) -as [string]
    if ($olVer) {
        $olVerClean = ($olVer -replace "`0", "").Trim()
        $installedVersions["ollama"] = $olVerClean
        if ($olVerClean -notmatch '0\.40\.26') {
            Write-Host "[WARN] Installed Ollama version ('$olVerClean') differs from tested version 0.40.26." -ForegroundColor Yellow
        }
    }
}
if (Get-Command docker -ErrorAction SilentlyContinue) {
    $dkVer = ((& docker --version 2>&1) | Select-Object -First 1) -as [string]
    if ($dkVer) {
        $installedVersions["docker"] = ($dkVer -replace "`0", "").Trim()
    }
}

# Check if Docker Desktop needs first-run ToS acceptance or a reboot
$dockerReady = $false
try {
    docker info *> $null
    if ($LASTEXITCODE -eq 0) { $dockerReady = $true }
} catch {}

if (-not $dockerReady) {
    Set-InstallState -RootDir $RootDir -Stage "awaiting_docker_ready" -Data @{
        tier               = $Tier
        installed_now      = $installedDockerNow
        installed_versions = $installedVersions
    }
    Write-Host "[ACTION REQUIRED] Docker Desktop is not ready yet. Reboot Windows if prompted, open Docker Desktop once to accept its license and start the Linux engine, then resume installation." -ForegroundColor Yellow
    exit 0
}

Set-InstallState -RootDir $RootDir -Stage "prereqs_ready" -Data @{
    tier               = $Tier
    installed_versions = $installedVersions
}
Write-Host "[OK] Prerequisites ready." -ForegroundColor Green
exit 0
