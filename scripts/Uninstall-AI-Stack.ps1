<#
.SYNOPSIS
    Cleanly tears down the local AI workstation (stops stack, removes Desktop shortcuts,
    restores Ollama env / .wslconfig / recorded firewall rules safely, and optionally purges models/data).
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

    [switch]$RestoreWslConfig,

    [string]$WslConfigPath = "",

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force

$paths = Resolve-AiStackPaths -RootDir $RootDir
$stopScript = Join-Path $RootDir "scripts\Stop-AI-Stack.ps1"
$skipped = New-Object System.Collections.Generic.List[string]

$expectedReenablePatterns = @(
    '*ollama*.exe',
    '*com.docker.backend.exe',
    '*llama-server.exe',
    '*\ComfyUI\.venv\*python*.exe',
    '*\ComfyUI-app\.venv\*python*.exe',
    '*\comfyui\.venv\*python*.exe',
    '*\uv\python\*python*.exe'
)

Write-Host "=== Local AI Workstation Uninstall (RootDir=$RootDir, DryRun=$DryRun) ===" -ForegroundColor Cyan

# 1. Stop running stack FIRST (before restoring env or removing firewall rules)
if (Test-Path -LiteralPath $stopScript) {
    if ($DryRun) {
        Write-Host "[DRY-RUN] Would run $stopScript" -ForegroundColor DarkCyan
    } else {
        & $stopScript -RootDir $RootDir
    }
}

# 2. Restore OLLAMA_* User env vars BEFORE removing firewall block rules
if ($ResetOllamaEnv) {
    $ollamaBackupPath = Join-Path $RootDir "state\ollama-env-backup.json"
    if ($DryRun) {
        Write-Host "[DRY-RUN] Would restore OLLAMA_* User env vars from $ollamaBackupPath (or unset if no backup)" -ForegroundColor DarkCyan
    } elseif (Test-Path -LiteralPath $ollamaBackupPath) {
        $backup = Get-Content -LiteralPath $ollamaBackupPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $backup.vars.PSObject.Properties) {
            if ([bool]$prop.Value.was_set) {
                [Environment]::SetEnvironmentVariable($prop.Name, [string]$prop.Value.value, "User")
            } else {
                [Environment]::SetEnvironmentVariable($prop.Name, $null, "User")
            }
        }
        Write-Host "[OK] Restored original OLLAMA_* User environment variables from backup." -ForegroundColor Green
    } else {
        $ollamaKeys = @(
            "OLLAMA_HOST", "OLLAMA_MODELS", "OLLAMA_FLASH_ATTENTION", "OLLAMA_KV_CACHE_TYPE",
            "OLLAMA_GPU_OVERHEAD", "OLLAMA_CONTEXT_LENGTH", "OLLAMA_MAX_LOADED_MODELS",
            "OLLAMA_NUM_PARALLEL", "OLLAMA_KEEP_ALIVE", "OLLAMA_NOHISTORY"
        )
        foreach ($k in $ollamaKeys) {
            [Environment]::SetEnvironmentVariable($k, $null, "User")
        }
        Write-Host "[OK] Cleared OLLAMA_* User environment variables (no backup file found)." -ForegroundColor Yellow
    }
}

# 3. Remove Desktop shortcuts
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

# 4. Optional firewall rule removal (requires Administrator; refuses while any backend is bound to 0.0.0.0)
if ($RemoveFirewallRules) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $ollamaHostEnv = [string]([Environment]::GetEnvironmentVariable("OLLAMA_HOST", "User"))
    $activeAllIfaces = @(
        try {
            [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
                Where-Object { $_.Port -in @(11434, 8188, 8085) -and $_.Address.ToString() -in @("0.0.0.0", "::") }
        } catch { @() }
    )
    if ($DryRun) {
        Write-Host "[DRY-RUN] Would remove Windows Firewall rules matching 'AI-Stack:*' and re-enable recorded disabled rules" -ForegroundColor DarkCyan
    } elseif ($ollamaHostEnv -like "0.0.0.0*" -or $activeAllIfaces.Count -gt 0) {
        $msg = "Refused to remove AI-Stack:* block rules while a backend or OLLAMA_HOST is still bound to 0.0.0.0. Stop backends and pass -ResetOllamaEnv first."
        Write-Host "[WARN] $msg" -ForegroundColor Yellow
        $skipped.Add($msg)
    } elseif (-not $isAdmin) {
        $msg = "-RemoveFirewallRules skipped: Administrator privileges are required."
        Write-Host "[WARN] $msg" -ForegroundColor Yellow
        $skipped.Add($msg)
    } else {
        Get-NetFirewallRule -DisplayName 'AI-Stack:*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        Write-Host "[OK] Removed AI-Stack:* Windows Firewall rules" -ForegroundColor Green

        $disabledRecordPath = Join-Path $RootDir "state\disabled-firewall-rules.json"
        if (Test-Path -LiteralPath $disabledRecordPath) {
            try {
                $recData = Get-Content -LiteralPath $disabledRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($rec in @($recData.rules)) {
                    $existingRule = Get-NetFirewallRule -Name $rec.name -ErrorAction SilentlyContinue
                    if (-not $existingRule) { continue }
                    $appFilter = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $existingRule -ErrorAction SilentlyContinue
                    $curProg = if ($appFilter) { [string]$appFilter.Program } else { "" }
                    $matchesExpected = $curProg -and ($curProg -ieq [string]$rec.program) -and ($expectedReenablePatterns | Where-Object { $curProg -like $_ })
                    if ($matchesExpected) {
                        Enable-NetFirewallRule -Name $rec.name
                        Write-Host "[OK] Re-enabled previously disabled rule: $($rec.display_name) ($curProg)" -ForegroundColor Green
                    }
                }
            } catch {
                $skipped.Add("Failed to process disabled-firewall-rules.json: $($_.Exception.Message)")
            }
        }
    }
}

# 5. Optional .wslconfig restore (only if unchanged since Init-StackConfig wrote it)
if ($RestoreWslConfig) {
    $targetWsl = if ([string]::IsNullOrWhiteSpace($WslConfigPath)) { Join-Path $env:USERPROFILE ".wslconfig" } else { $WslConfigPath }
    $wslStatePath = Join-Path $RootDir "state\wslconfig-backup.json"
    if ($DryRun) {
        Write-Host "[DRY-RUN] Would restore $targetWsl from $wslStatePath if unmodified since Init-StackConfig" -ForegroundColor DarkCyan
    } elseif (-not (Test-Path -LiteralPath $wslStatePath)) {
        $msg = "-RestoreWslConfig skipped: backup metadata $wslStatePath not found."
        Write-Host "[WARN] $msg" -ForegroundColor Yellow
        $skipped.Add($msg)
    } else {
        $bMeta = Get-Content -LiteralPath $wslStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $curSha = if (Test-Path -LiteralPath $targetWsl) { (Get-FileHash -LiteralPath $targetWsl -Algorithm SHA256).Hash.ToLowerInvariant() } else { "" }
        if ($bMeta.last_written_sha256 -and $curSha -ne ([string]$bMeta.last_written_sha256).ToLowerInvariant()) {
            $msg = "-RestoreWslConfig skipped: $targetWsl was edited after Init-StackConfig wrote it; leaving user edits intact."
            Write-Host "[WARN] $msg" -ForegroundColor Yellow
            if ($bMeta.backup_path -and (Test-Path -LiteralPath $bMeta.backup_path) -and (Test-Path -LiteralPath $targetWsl)) {
                $origLines = Get-Content -LiteralPath $bMeta.backup_path -Encoding UTF8
                $curLines = Get-Content -LiteralPath $targetWsl -Encoding UTF8
                Compare-Object -ReferenceObject $origLines -DifferenceObject $curLines | ForEach-Object {
                    Write-Host "  $($_.SideIndicator) $($_.InputObject)" -ForegroundColor DarkYellow
                }
            }
            $skipped.Add($msg)
        } elseif ([bool]$bMeta.existed) {
            if ($bMeta.backup_path -and (Test-Path -LiteralPath $bMeta.backup_path)) {
                Copy-Item -LiteralPath $bMeta.backup_path -Destination $targetWsl -Force
                Write-Host "[OK] Restored original $targetWsl from $($bMeta.backup_path)" -ForegroundColor Green
            } else {
                $skipped.Add("-RestoreWslConfig skipped: original backup file missing ($($bMeta.backup_path)).")
            }
        } else {
            if (Test-Path -LiteralPath $targetWsl) {
                Remove-Item -LiteralPath $targetWsl -Force
            }
            Write-Host "[OK] Removed $targetWsl (did not exist prior to installation)." -ForegroundColor Green
        }
    }
}

# 6. Optional model weights & caches purge (preserves Open WebUI user data / webui.db)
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

# 7. Optional destructive user data, secrets, configs & CA purge (explicit opt-in ONLY)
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
        (Join-Path $RootDir "probe.json"),
        (Join-Path $RootDir "asset-manifest.json"),
        (Join-Path $RootDir "state")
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

if (-not $DryRun -and $skipped.Count -gt 0) {
    Write-Host "`n[INCOMPLETE] Uninstall finished with $($skipped.Count) skipped item(s):" -ForegroundColor Yellow
    foreach ($s in $skipped) { Write-Host "  - $s" -ForegroundColor Yellow }
    exit 1
}

Write-Host "[OK] Uninstall complete (DryRun=$DryRun)." -ForegroundColor Green
exit 0
