<#
.SYNOPSIS
    Cleanly tears down the local AI workstation (stops stack, removes Desktop shortcuts,
    optionally removes AI-Stack:* Windows Firewall rules and model/data directories).
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Uninstall-AI-Stack.ps1 -RootDir C:\AI -DryRun
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RootDir,

    [switch]$RemoveFirewallRules,

    [switch]$PurgeModels,

    [switch]$PurgeUserData,

    [switch]$ResetOllamaEnv,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force

$paths = Resolve-AiStackPaths -RootDir $RootDir
$stopScript = if (Test-Path -LiteralPath (Join-Path $RootDir "scripts\Stop-AI-Stack.ps1")) {
    Join-Path $RootDir "scripts\Stop-AI-Stack.ps1"
} else {
    Join-Path $RootDir "Stop-KI-Stack.ps1"
}

Write-Host "=== Local AI Workstation Uninstall (RootDir=$RootDir, DryRun=$DryRun) ===" -ForegroundColor Cyan

# 1. Stop running stack
if (Test-Path -LiteralPath $stopScript) {
    if ($DryRun) {
        Write-Host "[DRY-RUN] Would run $stopScript" -ForegroundColor DarkCyan
    } else {
        & $stopScript -RootDir $RootDir
    }
}

# 2. Remove Desktop shortcuts (skip cleanly if Desktop folder path is empty/unavailable)
$desktop = Get-DesktopPath
if (-not [string]::IsNullOrWhiteSpace($desktop)) {
    foreach ($scName in @("Start AI Stack.lnk", "Stop AI Stack.lnk")) {
        $scPath = Join-Path $desktop $scName
        if (Test-Path -LiteralPath $scPath) {
            if ($DryRun) {
                Write-Host "[DRY-RUN] Would remove Desktop shortcut: $scPath" -ForegroundColor DarkCyan
            } else {
                Remove-Item -LiteralPath $scPath -Force
                Write-Host "[OK] Removed Desktop shortcut: $scName" -ForegroundColor Green
            }
        }
    }
} else {
    Write-Host "[INFO] Desktop folder path is empty; skipping Desktop shortcut removal." -ForegroundColor DarkGray
}

# 3. Optional firewall rule removal (requires Administrator)
if ($RemoveFirewallRules) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($DryRun) {
        Write-Host "[DRY-RUN] Would remove Windows Firewall rules matching 'AI-Stack:*'" -ForegroundColor DarkCyan
    } elseif (-not $isAdmin) {
        Write-Host "[WARN] -RemoveFirewallRules requires Administrator privileges; skipping firewall cleanup." -ForegroundColor Yellow
    } else {
        Get-NetFirewallRule -DisplayName 'KI-Setup:*', 'AI-Stack:*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        Write-Host "[OK] Removed AI-Stack:* / KI-Setup:* Windows Firewall rules" -ForegroundColor Green
    }
}

# 4. Optional model weights & caches purge (preserves Open WebUI user data / webui.db)
if ($PurgeModels) {
    $modelTargets = @(
        (Join-Path $RootDir "ComfyUI-app"),
        (Join-Path $RootDir "models"),
        (Join-Path $RootDir "ollama\models"),
        (Join-Path $paths.DockerDir "speaches-cache"),
        (Join-Path $paths.DockerDir "docling-cache"),
        (Join-Path $paths.DockerDir "tts-router\models")
    )
    if (Test-Path -LiteralPath (Join-Path $RootDir "ComfyUI\main.py")) {
        $modelTargets += (Join-Path $RootDir "ComfyUI")
    }
    foreach ($t in $modelTargets) {
        if (Test-Path -LiteralPath $t) {
            if ($DryRun) {
                Write-Host "[DRY-RUN] Would delete model/runtime directory: $t" -ForegroundColor DarkCyan
            } else {
                Remove-Item -LiteralPath $t -Recurse -Force
                Write-Host "[OK] Deleted: $t" -ForegroundColor Yellow
            }
        }
    }
    if (Test-Path -LiteralPath $paths.LlamaDir) {
        Get-ChildItem -LiteralPath $paths.LlamaDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @(".exe", ".dll") } |
            ForEach-Object {
                if ($DryRun) { Write-Host "[DRY-RUN] Would delete: $($_.FullName)" -ForegroundColor DarkCyan }
                else { Remove-Item -LiteralPath $_.FullName -Force; Write-Host "[OK] Deleted: $($_.Name)" -ForegroundColor Yellow }
            }
    }
}

# 5. Optional destructive user data, secrets, configs & CA purge (explicit opt-in ONLY)
if ($PurgeUserData) {
    $userDataTargets = @(
        (Join-Path $paths.DockerDir "data"),
        (Join-Path $paths.DockerDir "caddy"),
        (Join-Path $paths.DockerDir "caddy-root-ca.crt"),
        (Join-Path $paths.DockerDir "Caddyfile"),
        (Join-Path $paths.DockerDir "searxng\settings.yml"),
        (Join-Path $paths.DockerDir ".env"),
        (Join-Path $paths.DockerDir ".last_sync_hash"),
        (Join-Path $paths.DockerDir ".last_fw_sig"),
        (Join-Path $paths.LlamaDir "presets.ini"),
        (Join-Path $RootDir "stack.config.json"),
        (Join-Path $RootDir "install-state.json"),
        (Join-Path $RootDir "probe.json")
    )
    foreach ($t in $userDataTargets) {
        if (Test-Path -LiteralPath $t) {
            if ($DryRun) {
                Write-Host "[DRY-RUN] Would delete user data/config: $t" -ForegroundColor DarkCyan
            } else {
                Remove-Item -LiteralPath $t -Recurse -Force
                Write-Host "[OK] Deleted: $t" -ForegroundColor Yellow
            }
        }
    }
    $certStores = @("Cert:\CurrentUser\Root")
    $isAdminNow = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdminNow) { $certStores += "Cert:\LocalMachine\Root" }
    foreach ($storePath in $certStores) {
        Get-ChildItem -Path $storePath -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -like '*Caddy Local Authority*' } |
            ForEach-Object {
                if ($DryRun) { Write-Host "[DRY-RUN] Would remove cert $($_.Thumbprint) from $storePath" -ForegroundColor DarkCyan }
                else { Remove-Item -LiteralPath $_.PSPath -Force; Write-Host "[OK] Removed Caddy Local Authority cert from $storePath" -ForegroundColor Yellow }
            }
    }
}

# 5. Optional OLLAMA_* User env var cleanup
if ($ResetOllamaEnv) {
    $ollamaKeys = @(
        "OLLAMA_HOST", "OLLAMA_MODELS", "OLLAMA_FLASH_ATTENTION", "OLLAMA_KV_CACHE_TYPE",
        "OLLAMA_GPU_OVERHEAD", "OLLAMA_CONTEXT_LENGTH", "OLLAMA_MAX_LOADED_MODELS",
        "OLLAMA_NUM_PARALLEL", "OLLAMA_KEEP_ALIVE", "OLLAMA_NOHISTORY"
    )
    foreach ($k in $ollamaKeys) {
        if ($DryRun) { Write-Host "[DRY-RUN] Would unset User env var: $k" -ForegroundColor DarkCyan }
        else { [Environment]::SetEnvironmentVariable($k, $null, "User") }
    }
    if (-not $DryRun) { Write-Host "[OK] Cleared OLLAMA_* User environment variables." -ForegroundColor Yellow }
}

Write-Host "[OK] Uninstall complete (DryRun=$DryRun)." -ForegroundColor Green
exit 0
