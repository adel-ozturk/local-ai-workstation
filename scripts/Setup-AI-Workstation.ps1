<#
.SYNOPSIS
    Single-command orchestrator for the modular Windows 11 local AI workstation.
    Enforces read-only planning (-Phase plan), explicit user approval (-Phase apply -Approved),
    resumable execution via install-state.json, and strict offline verification (-Phase verify).
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase plan -Json
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase apply -Modules core,rag,search,voice -Approved
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify
#>
[CmdletBinding()]
param(
    [ValidateSet("plan", "apply", "upgrade", "verify", "diagnose")]
    [string]$Phase = "plan",

    [string]$RootDir = "",

    [string]$ProbeJson = "",

    [string[]]$Modules = @(),

    [string[]]$ChatModels = @(),

    [string[]]$VoiceLanguages = @(),

    [string[]]$ComfyPipelines = @(),

    [int]$WebUiPort = 0,

    [switch]$LanMode,

    [string]$LanIp = "",

    [string]$LanSubnet = "",

    [string]$Hostname = "",

    [switch]$CreateShortcuts,

    [switch]$Approved,

    [switch]$SkipFirewall,

    [switch]$AcceptUnprotectedBackends,

    [switch]$IgnoreDiskCheck,

    [switch]$ForceIncompatible,

    [switch]$RefreshFromProbe,

    [switch]$AllowOneDrive,

    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force
Update-SessionPath

$RootDir = Resolve-AiStackRoot -ScriptDir $PSScriptRoot -ExplicitRoot $RootDir
$paths = Resolve-AiStackPaths -RootDir $RootDir

$probeScript = Join-Path $PSScriptRoot "Probe-Hardware.ps1"
$curatedScript = Join-Path $PSScriptRoot "Get-CuratedModels.ps1"
$prereqsScript = Join-Path $PSScriptRoot "Install-Prereqs.ps1"
$initScript = Join-Path $PSScriptRoot "Init-StackConfig.ps1"
$assetsScript = Join-Path $PSScriptRoot "Install-ModuleAssets.ps1"
$testScript = Join-Path $PSScriptRoot "Test-AI-Stack.ps1"
$startScript = Join-Path $PSScriptRoot "Start-AI-Stack.ps1"
$fwScript = Join-Path $PSScriptRoot "harden_firewall.ps1"

$probePath = if (-not [string]::IsNullOrWhiteSpace($ProbeJson)) { $ProbeJson } else { Join-Path $RootDir "probe.json" }
$existingCfgPath = Join-Path $RootDir "stack.config.json"
$hasExistingCfg = Test-Path -LiteralPath $existingCfgPath

if ($Phase -eq "diagnose") {
    & $testScript -RootDir $RootDir -Diagnose
    exit $LASTEXITCODE
}

if ($Phase -eq "plan") {
    if ([string]::IsNullOrWhiteSpace($ProbeJson)) {
        $probeRaw = (& $probeScript -OutFile $probePath -Json) -join "`n"
    } else {
        if (-not (Test-Path -LiteralPath $probePath)) { throw "ProbeJson not found: $probePath" }
        $probeRaw = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8
    }
    $probe = $probeRaw | ConvertFrom-Json
    $curatedRaw = (& $curatedScript -RootDir $RootDir -ProbeJson $probePath -Json) -join "`n"
    $curated = $curatedRaw | ConvertFrom-Json

    $warnings = New-Object System.Collections.Generic.List[string]
    if (Test-IsOneDrivePath $RootDir) {
        $warnings.Add("Install folder '$RootDir' is inside OneDrive. Relocate to a local path like C:\AI or E:\LocalAI before applying.")
    }
    if ($probe.cpu -and $probe.cpu.PSObject.Properties["wmi_available"] -and (-not [bool]$probe.cpu.wmi_available)) {
        $warnings.Add("WMI/CIM is restricted in this shell (sandboxed agent terminal). Run Phases 1-8 outside the sandbox or in Windows PowerShell.")
    }
    if ($probe.gpu -and $probe.gpu.PSObject.Properties["non_nvidia_gpu_detected"] -and [bool]$probe.gpu.non_nvidia_gpu_detected) {
        $warnings.Add("No NVIDIA CUDA GPU detected (AMD/Intel GPU found). Use T0 CPU-only modules (core, search, optional rag).")
    }
    if ($probe.gpu -and $probe.gpu.PSObject.Properties["high_vram_in_use"] -and [bool]$probe.gpu.high_vram_in_use) {
        $warnings.Add("More than 2000 MiB VRAM is currently in use. Close games or heavy GPU apps before benchmarking/running models.")
    }
    if ($probe.tools -and $probe.tools.wsl -and $probe.tools.wsl.PSObject.Properties["wsl_enabled"] -and (-not [bool]$probe.tools.wsl.wsl_enabled)) {
        $warnings.Add("WSL2 does not appear enabled yet. Install-Prereqs will pause for 'wsl --install --no-distribution' + reboot.")
    }

    $suggestedPort = 3000
    if ($hasExistingCfg) {
        try {
            $exCfg = Get-Content -LiteralPath $existingCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($exCfg.PSObject.Properties["webui_port"] -and $exCfg.webui_port) {
                $suggestedPort = [int]$exCfg.webui_port
            }
        } catch {}
    } elseif ($probe.occupied_ports -and $probe.occupied_ports.PSObject.Properties["3000"] -and $probe.occupied_ports."3000") {
        $suggestedPort = 3001
        $warnings.Add("Port 3000 is currently occupied by '$($probe.occupied_ports.'3000')'; defaulting suggested WebUI port to 3001.")
    }
    if ($probe.network -and $probe.network.network_category -eq "Public") {
        $warnings.Add("Active network profile on '$($probe.network.interface)' is Public. Switch to Private if enabling lan-https.")
    }

    $recMods = if ($probe.recommendation -and $probe.recommendation.recommended_modules) { @($probe.recommendation.recommended_modules) } else { @("core", "search") }
    $wslMemPlan = if ($probe.recommendation -and $probe.recommendation.PSObject.Properties["wsl_memory_gb"] -and $probe.recommendation.wsl_memory_gb) { [int]$probe.recommendation.wsl_memory_gb } else { 8 }
    $lowRamPlan = if ($probe.recommendation -and $probe.recommendation.PSObject.Properties["low_ram_mode"] -and $null -ne $probe.recommendation.low_ram_mode) { [bool]$probe.recommendation.low_ram_mode } else { $false }
    $tierStatusPlan = if ($probe.recommendation -and $probe.recommendation.PSObject.Properties["tier_status"] -and $probe.recommendation.tier_status) { [string]$probe.recommendation.tier_status } elseif ($probe.recommendation.tier -eq "T3" -and $probe.ram -and $probe.ram.total_gib -ge 30) { "tested" } else { "experimental" }
    $memBudgetPlan = Get-MemoryBudget -Modules $recMods -WslMemoryGb $wslMemPlan -SwapGb 4 -LowRamMode $lowRamPlan
    if ($memBudgetPlan.exceeds_vm) {
        $warnings.Add($memBudgetPlan.message)
    }
    $portFlag = if ($suggestedPort -ne 3000) { " -WebUiPort $suggestedPort" } else { "" }
    $nextCmd = "powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase apply -RootDir `"$RootDir`" -Modules `"$($recMods -join ',')`"$portFlag -Approved"

    $existingState = Get-InstallState -RootDir $RootDir
    $planObj = [ordered]@{
        phase          = "plan"
        root_dir       = $RootDir
        probe_file     = $probePath
        install_state  = $existingState
        suggested_port = $suggestedPort
        tier_status    = $tierStatusPlan
        memory_budget  = $memBudgetPlan
        warnings       = $warnings.ToArray()
        probe          = $probe
        curated_models = $curated
        next_command   = $nextCmd
    }

    if ($Json) {
        $planObj | ConvertTo-Json -Depth 8
    } else {
        $blockedNames = @(Get-BlockedModuleNames $probe.recommendation.blocked_modules)
        Write-Host "=== Local AI Workstation Plan (Read-Only) ===" -ForegroundColor Cyan
        Write-Host "RootDir:       $RootDir"
        Write-Host "Tier:          $($probe.recommendation.tier) ($tierStatusPlan) (Recommended modules: $($recMods -join ', '))" -ForegroundColor Green
        Write-Host "Memory budget: $($memBudgetPlan.message)"
        Write-Host "Blocked mods:  $($blockedNames -join ', ')"
        Write-Host "Suggested port:$suggestedPort"
        if ($warnings.Count -gt 0) {
            Write-Host "`nWarnings:" -ForegroundColor Yellow
            foreach ($w in $warnings) { Write-Host "  - $w" -ForegroundColor Yellow }
        }
        Write-Host "`nNext step (only after user approval):" -ForegroundColor Cyan
        Write-Host "  $nextCmd"
    }
    exit 0
}

if ($Phase -eq "apply") {
    if (-not $Approved) {
        Write-Host "[BLOCKED] -Phase apply requires explicit user approval (-Approved). Run '-Phase plan' first, present the summary card (hardware tier, modules, models, disk impact, manual prompts) to the user, and re-run with -Approved only after confirmation." -ForegroundColor Red
        exit 2
    }

    if ((Test-IsOneDrivePath $RootDir) -and (-not $AllowOneDrive)) {
        throw "Refusing to install inside OneDrive folder '$RootDir'. Choose a local path like C:\AI or E:\LocalAI (or pass -AllowOneDrive)."
    }

    if ($hasExistingCfg) {
        Write-Host "[BACKUP] Existing install detected; creating online state backup..." -ForegroundColor Cyan
        $bak = Backup-StackState -RootDir $RootDir
        Write-Host "      [OK] Backed up $($bak.files -join ', ') to $($bak.backup_dir)" -ForegroundColor Green
    }

    if ([string]::IsNullOrWhiteSpace($ProbeJson)) {
        Write-Host "[1/7] Running fresh hardware probe ($probePath)..." -ForegroundColor Cyan
        & $probeScript -OutFile $probePath -Json *> $null
    }
    $probe = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8 | ConvertFrom-Json

    # Step 19: guard against silent LAN IP/subnet drift when lan-https is enabled
    if ($hasExistingCfg) {
        try {
            $prevLanCfg = Get-Content -LiteralPath $existingCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $prevLanOn = ($prevLanCfg.PSObject.Properties["lan_enabled"] -and [bool]$prevLanCfg.lan_enabled) -or ($Modules -contains "lan-https") -or $LanMode
            if ($prevLanOn -and $probe.network -and (-not $RefreshFromProbe) -and [string]::IsNullOrWhiteSpace($LanIp) -and [string]::IsNullOrWhiteSpace($LanSubnet)) {
                $probedIp = if ($probe.network.ip) { [string]$probe.network.ip } else { "" }
                $probedSub = if ($probe.network.subnet_cidr) { [string]$probe.network.subnet_cidr } else { "" }
                $storedIp = if ($prevLanCfg.PSObject.Properties["lan_ip"] -and $prevLanCfg.lan_ip) { [string]$prevLanCfg.lan_ip } else { "" }
                $storedSub = if ($prevLanCfg.PSObject.Properties["lan_subnet"] -and $prevLanCfg.lan_subnet) { [string]$prevLanCfg.lan_subnet } else { "" }
                if (($probedIp -and $storedIp -and $probedIp -ne $storedIp) -or ($probedSub -and $storedSub -and $probedSub -ne $storedSub)) {
                    Write-Host "[ERROR] Network changed since last setup (stored: $storedIp / $storedSub, probed: $probedIp / $probedSub)." -ForegroundColor Red
                    Write-Host "        Option 1: Keep the configured address explicitly with -LanIp `"$storedIp`" -LanSubnet `"$storedSub`"." -ForegroundColor Yellow
                    Write-Host "        Option 2: Accept the newly probed address and regenerate config/firewall with -RefreshFromProbe." -ForegroundColor Yellow
                    exit 1
                }
            }
        } catch {}
    }

    Write-Host "[2/7] Checking/installing prerequisites..." -ForegroundColor Cyan
    & $prereqsScript -RootDir $RootDir -ProbeJson $probePath
    $prExit = $LASTEXITCODE
    $st = Get-InstallState -RootDir $RootDir
    if ($st -and $st.stage -in @("awaiting_wsl_install", "awaiting_docker_ready", "blocked_virtualization")) {
        Write-Host "[PAUSED] Setup checkpointed at stage '$($st.stage)'. Complete the manual step above, then re-run this exact command to resume." -ForegroundColor Yellow
        exit $(if ($prExit -ne 0) { $prExit } else { 0 })
    }
    if ($prExit -ne 0) { exit $prExit }

    Write-Host "[3/7] Generating stack configuration..." -ForegroundColor Cyan
    $initArgs = @{
        RootDir   = $RootDir
        ProbeJson = $probePath
    }
    if ($Modules.Count -gt 0) { $initArgs["Modules"] = $Modules }
    elseif (-not (Test-Path -LiteralPath (Join-Path $RootDir "stack.config.json")) -and $probe.recommendation -and $probe.recommendation.recommended_modules) {
        $initArgs["Modules"] = @($probe.recommendation.recommended_modules)
    }
    if ($ChatModels.Count -gt 0) { $initArgs["ChatModels"] = $ChatModels }
    if ($VoiceLanguages.Count -gt 0) { $initArgs["VoiceLanguages"] = $VoiceLanguages }
    if ($ComfyPipelines.Count -gt 0) { $initArgs["ComfyPipelines"] = $ComfyPipelines }
    if ($WebUiPort -gt 0) { $initArgs["WebUiPort"] = $WebUiPort }
    elseif ((-not $hasExistingCfg) -and $probe.occupied_ports -and $probe.occupied_ports.PSObject.Properties["3000"] -and $probe.occupied_ports."3000") {
        $initArgs["WebUiPort"] = 3001
    }
    if ($LanMode) { $initArgs["LanMode"] = $true }
    if (-not [string]::IsNullOrWhiteSpace($LanIp)) { $initArgs["LanIp"] = $LanIp }
    if (-not [string]::IsNullOrWhiteSpace($LanSubnet)) { $initArgs["LanSubnet"] = $LanSubnet }
    if (-not [string]::IsNullOrWhiteSpace($Hostname)) { $initArgs["Hostname"] = $Hostname }
    if ($CreateShortcuts) { $initArgs["CreateShortcuts"] = $true }
    if ($ForceIncompatible) { $initArgs["ForceIncompatible"] = $true }
    if ($RefreshFromProbe) { $initArgs["RefreshFromProbe"] = $true }
    if ($AllowOneDrive) { $initArgs["AllowOneDrive"] = $true }
    & $initScript @initArgs

    $cfg = Get-Content -LiteralPath (Join-Path $RootDir "stack.config.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $finalPort = if ($cfg.webui_port) { [int]$cfg.webui_port } else { 3000 }
    $lanEnabled = [bool]$cfg.lan_enabled

    Write-Host "[4/7] Checking Windows Firewall rules..." -ForegroundColor Cyan
    $existingFw = @(Get-NetFirewallRule -DisplayName 'AI-Stack:*' -ErrorAction SilentlyContinue)
    $hasVeth = (@(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -like 'vEthernet*' })).Count -gt 0
    $fwSig = "$lanEnabled|$($cfg.lan_subnet)|$finalPort|pinned=$hasVeth"
    $fwSigFile = Join-Path $paths.DockerDir ".last_fw_sig"
    $prevFwSig = if (Test-Path -LiteralPath $fwSigFile) { (Get-Content -LiteralPath $fwSigFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
    $needsFwUpdate = ($existingFw.Count -eq 0) -or ($prevFwSig -ne $fwSig)
    if ($needsFwUpdate -and (-not $SkipFirewall) -and (Test-Path -LiteralPath $fwScript)) {
        $fwArgList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$fwScript`"", "-WebUiPort", "$finalPort")
        if ($lanEnabled) {
            $fwArgList += @("-LanSubnet", "`"$($cfg.lan_subnet)`"")
            if ($probe.network -and $probe.network.network_category -eq "Public" -and $probe.network.interface) {
                $fwArgList += @("-SetInterfacePrivate", "`"$($probe.network.interface)`"")
            }
        } else {
            $fwArgList += "-LocalhostOnly"
        }
        Write-Host "      Requesting one Administrator UAC prompt for Windows Firewall rules..." -ForegroundColor Yellow
        try {
            $fwProc = Start-Process -FilePath "powershell.exe" -ArgumentList ($fwArgList -join " ") -Verb RunAs -Wait -PassThru
        } catch {
            throw "Windows Firewall elevation was cancelled or failed ($($_.Exception.Message)). Re-run after approving UAC, or run harden_firewall.ps1 manually as Administrator and re-run with -SkipFirewall."
        }
        if ($fwProc.ExitCode -ne 0) {
            throw "harden_firewall.ps1 failed (exit $($fwProc.ExitCode))."
        }
        Write-Utf8NoBomLf -Path $fwSigFile -Content "$fwSig`n"
    } else {
        Write-Host "      [OK] Firewall rules up to date or -SkipFirewall specified." -ForegroundColor Green
    }

    Write-Host "[5/7] Choosing backend bind address and configuring Ollama..." -ForegroundColor Cyan
    $backendBind = Get-BackendBindAddress -RootDir $RootDir -SkipFirewall:$SkipFirewall -AcceptUnprotectedBackends:$AcceptUnprotectedBackends
    Write-Host "      [OK] Backend bind address: $backendBind" -ForegroundColor Green
    $ollamaCtx = if ($probe.recommendation -and $probe.recommendation.ollama_context_length) { [int]$probe.recommendation.ollama_context_length } else { 16384 }
    $ollamaMaxLoaded = if ($probe.recommendation -and $probe.recommendation.ollama_max_loaded_models) { [int]$probe.recommendation.ollama_max_loaded_models } else { 2 }
    [void](Set-OllamaHostConfig -RootDir $RootDir -BindAddress $backendBind -OllamaContextLength $ollamaCtx -OllamaMaxLoadedModels $ollamaMaxLoaded)

    Write-Host "[6/7] Downloading/installing module assets..." -ForegroundColor Cyan
    $assetArgs = @{ RootDir = $RootDir }
    if ($IgnoreDiskCheck) { $assetArgs["IgnoreDiskCheck"] = $true }
    & $assetsScript @assetArgs

    Write-Host "[7/7] First-boot online cache bootstrap..." -ForegroundColor Cyan
    & $startScript -RootDir $RootDir -BootstrapOnline -NoBrowser -AcceptUnprotectedBackends:$AcceptUnprotectedBackends
    if ($LASTEXITCODE -ne 0) {
        throw "Start-AI-Stack.ps1 -BootstrapOnline failed (exit $LASTEXITCODE)."
    }

    Write-Host "`n=== Action Required Before Final Verification ===" -ForegroundColor Cyan
    if ($lanEnabled) {
        Write-Host "LAN access stays off until you create the admin account at http://localhost:${finalPort}" -ForegroundColor Yellow
    }
    Write-Host "1. Open http://localhost:${finalPort} in your browser and create the first Admin account." -ForegroundColor Yellow
    Write-Host "2. Then run final sync, offline lock, and strict verification:" -ForegroundColor Yellow
    Write-Host "   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify -RootDir `"$RootDir`""
    exit 0
}

if ($Phase -eq "upgrade") {
    if (-not $Approved) {
        Write-Host "[BLOCKED] -Phase upgrade requires explicit user approval (-Approved)." -ForegroundColor Red
        exit 2
    }
    if ((Test-IsOneDrivePath $RootDir) -and (-not $AllowOneDrive)) {
        throw "Refusing to upgrade inside OneDrive folder '$RootDir'."
    }
    Write-Host "[1/7] Backing up existing state (online SQLite backup)..." -ForegroundColor Cyan
    $bak = Backup-StackState -RootDir $RootDir
    Write-Host "      [OK] Backup saved to $($bak.backup_dir)" -ForegroundColor Green

    if ([string]::IsNullOrWhiteSpace($ProbeJson)) {
        Write-Host "[2/7] Running fresh hardware probe ($probePath)..." -ForegroundColor Cyan
        & $probeScript -OutFile $probePath -Json *> $null
    }
    $probe = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8 | ConvertFrom-Json

    Write-Host "[3/7] Updating stack configuration (preserving user edits)..." -ForegroundColor Cyan
    $initUpArgs = @{ RootDir = $RootDir; ProbeJson = $probePath }
    if ($Modules.Count -gt 0) { $initUpArgs["Modules"] = $Modules }
    if ($LanIp) { $initUpArgs["LanIp"] = $LanIp }
    if ($LanSubnet) { $initUpArgs["LanSubnet"] = $LanSubnet }
    if ($RefreshFromProbe) { $initUpArgs["RefreshFromProbe"] = $true }
    if ($ForceIncompatible) { $initUpArgs["ForceIncompatible"] = $true }
    & $initScript @initUpArgs

    $cfgUp = Get-Content -LiteralPath (Join-Path $RootDir "stack.config.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $upPort = if ($cfgUp.webui_port) { [int]$cfgUp.webui_port } else { 3000 }
    $upLan = [bool]$cfgUp.lan_enabled

    Write-Host "[4/7] Checking Windows Firewall rules..." -ForegroundColor Cyan
    if ((-not $SkipFirewall) -and (Test-Path -LiteralPath $fwScript) -and (-not (Test-BackendFirewallRules))) {
        $fwArgList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$fwScript`"", "-WebUiPort", "$upPort")
        if ($upLan) { $fwArgList += @("-LanSubnet", "`"$($cfgUp.lan_subnet)`"") } else { $fwArgList += "-LocalhostOnly" }
        $fwProc = Start-Process -FilePath "powershell.exe" -ArgumentList ($fwArgList -join " ") -Verb RunAs -Wait -PassThru
        if ($fwProc.ExitCode -ne 0) { throw "harden_firewall.ps1 failed (exit $($fwProc.ExitCode))." }
    }

    Write-Host "[5/7] Updating pinned components & verifying assets..." -ForegroundColor Cyan
    $assetUpArgs = @{ RootDir = $RootDir }
    if ($IgnoreDiskCheck) { $assetUpArgs["IgnoreDiskCheck"] = $true }
    & $assetsScript @assetUpArgs

    Write-Host "[6/7] Rebuilding local Docker images and restarting stack..." -ForegroundColor Cyan
    & $startScript -RootDir $RootDir -Rebuild -NoBrowser -AcceptUnprotectedBackends:$AcceptUnprotectedBackends
    if ($LASTEXITCODE -ne 0) { throw "Start-AI-Stack.ps1 -Rebuild failed (exit $LASTEXITCODE)." }

    Write-Host "[7/7] Running strict post-upgrade verification..." -ForegroundColor Cyan
    & $testScript -RootDir $RootDir -Strict
    exit $LASTEXITCODE
}

if ($Phase -eq "verify") {
    $cfgVerify = if (Test-Path -LiteralPath $existingCfgPath) { Get-Content -LiteralPath $existingCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
    $verifyPort = if ($cfgVerify -and $cfgVerify.webui_port) { [int]$cfgVerify.webui_port } else { 3000 }
    $verifyLan = if ($cfgVerify -and $cfgVerify.PSObject.Properties["lan_enabled"]) { [bool]$cfgVerify.lan_enabled } else { $false }

    if (-not (Test-AdminExists -DockerDir $paths.DockerDir)) {
        Write-Host "[BLOCKED] No Open WebUI admin account exists yet. Create the admin account at http://localhost:${verifyPort} first, then re-run '-Phase verify'." -ForegroundColor Red
        exit 1
    }

    Write-Host "[1/3] Syncing Open WebUI SQLite config..." -ForegroundColor Cyan
    $syncOut = docker exec open-webui python3 /app/sync_webui_config.py 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "sync_webui_config.py failed (exit $LASTEXITCODE): $($syncOut -join ' ')"
    }
    Write-Host "      $($syncOut -join ' ')" -ForegroundColor Green

    Write-Host "[2/3] Locking offline mode (HF_HUB_OFFLINE=1)..." -ForegroundColor Cyan
    & $startScript -RootDir $RootDir -NoBrowser -AcceptUnprotectedBackends:$AcceptUnprotectedBackends
    if ($LASTEXITCODE -ne 0) {
        throw "Offline restart failed (exit $LASTEXITCODE)."
    }

    if ($verifyLan) {
        $caFile = Join-Path $paths.DockerDir "caddy-root-ca.crt"
        $caTrusted = @(Get-ChildItem -Path Cert:\LocalMachine\Root, Cert:\CurrentUser\Root -ErrorAction SilentlyContinue | Where-Object { $_.Subject -like '*Caddy Local Authority*' })
        if ($caTrusted.Count -eq 0) {
            Set-InstallState -RootDir $RootDir -Stage "awaiting_ca_trust" -Data @{ ca_file = $caFile }
            Write-Host "`n[ACTION REQUIRED] Caddy is now running and exported its local Root CA to: $caFile" -ForegroundColor Yellow
            Write-Host "Trust the CA manually (opens a Windows Security Warning Yes/No popup):" -ForegroundColor Yellow
            Write-Host "  Import-Certificate -FilePath `"$caFile`" -CertStoreLocation Cert:\CurrentUser\Root"
            Write-Host "Then re-run this exact verify command to complete verification:" -ForegroundColor Yellow
            Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase verify -RootDir `"$RootDir`""
            exit 0
        }
    }

    Write-Host "[3/3] Running strict post-install verification..." -ForegroundColor Cyan
    $fwSigFileVerify = Join-Path $paths.DockerDir ".last_fw_sig"
    if (Test-Path -LiteralPath $fwSigFileVerify) {
        $verifyFwSig = (Get-Content -LiteralPath $fwSigFileVerify -Raw -ErrorAction SilentlyContinue).Trim()
        $hasVethNow = (@(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -like 'vEthernet*' })).Count -gt 0
        if ($verifyFwSig -like '*|pinned=False' -and $hasVethNow) {
            Write-Host "[ERROR] Firewall Allow rules were applied before WSL2 started (not pinned to vEthernet*). Re-run '$fwScript' as Administrator (or '-Phase apply -Approved') to pin them, then re-run '-Phase verify'." -ForegroundColor Red
            exit 1
        }
    }
    & $testScript -RootDir $RootDir -Strict
    exit $LASTEXITCODE
}
