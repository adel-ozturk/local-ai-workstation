<#
.SYNOPSIS
    Idempotently generates secrets, .env, Caddyfile, SearXNG settings, presets.ini,
    stack.config.json, and safely merges .wslconfig for local-ai-workstation.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Init-StackConfig.ps1 -RootDir C:\AI -Modules core,search -Tier T2
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RootDir,

    [string]$ProbeJson = "",

    [string[]]$Modules = @("core", "search"),

    [string]$Tier = "T3",

    [double]$CudaVersion = 13.0,

    [string]$PytorchCudaIndex = "https://download.pytorch.org/whl/cu130",

    [bool]$UseSageAttention = $true,

    [switch]$LanMode,

    [string]$LanIp = "192.168.1.100",

    [string]$LanSubnet = "192.168.1.0/24",

    [string]$Hostname = "ai-workstation.local",

    [int]$WebUiPort = 3000,

    [string[]]$VoiceLanguages = @("en"),

    [string[]]$ComfyPipelines = @(),

    [string[]]$ChatModels = @(),

    [string]$RagEmbedModel = "bge-m3:latest",

    [string]$VoiceModelId = "gemma4-voice:e4b",

    [string]$ComfyFlags = "",

    [int]$WslMemoryGb = 8,

    [switch]$LowRamMode,

    [int]$RerankerThreads = 6,

    [int]$WhisperThreads = 6,

    [int]$DoclingThreads = 4,

    [int]$PiperThreads = 4,

    [bool]$PreserveExistingSecrets = $true,

    [switch]$SkipWslConfig,

    [string]$WslConfigPath = "",

    [switch]$SkipState,

    [switch]$CreateShortcuts,

    [switch]$RefreshFromProbe,

    [switch]$ForceIncompatible,

    [switch]$AllowOneDrive,

    [switch]$SkipAutoProbe
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force

# Refuse OneDrive-synced install roots (syncs 50-120 GB of weights & corrupts SQLite webui.db)
if ((Test-IsOneDrivePath -TargetPath $RootDir) -and -not $AllowOneDrive) {
    throw "Refusing to initialize stack inside a OneDrive-synced folder ('$RootDir'). OneDrive will lock SQLite (webui.db) and try to sync 50-120 GB of model weights. Choose a local path like C:\AI or E:\LocalAI (or pass -AllowOneDrive to override)."
}

# Precedence: 1) probe.json hardware defaults -> 2) existing stack.config.json (Day-2 preservation, unless -RefreshFromProbe) -> 3) explicit CLI args
$probe = $null
$probeRecPipelines = @()
$probeBlockedModules = @()
$probePath = if (-not [string]::IsNullOrWhiteSpace($ProbeJson)) { $ProbeJson } else { Join-Path $RootDir "probe.json" }
if ((-not (Test-Path -LiteralPath $probePath)) -and (-not $SkipAutoProbe) -and (-not $PSBoundParameters.ContainsKey("ProbeJson")) -and (-not $PSBoundParameters.ContainsKey("Tier"))) {
    $probeScript = Join-Path $PSScriptRoot "Probe-Hardware.ps1"
    if (Test-Path -LiteralPath $probeScript) {
        Write-Host "[INFO] probe.json not found in $RootDir; auto-running Probe-Hardware.ps1 so hardware defaults match this PC..." -ForegroundColor DarkCyan
        try {
            & $probeScript -OutFile $probePath -Json *> $null
        } catch {
            Write-Host "[WARN] Auto-probe failed ($($_.Exception.Message)); continuing with provided/default values." -ForegroundColor Yellow
        }
    }
}
if (Test-Path -LiteralPath $probePath) {
    try {
        $probe = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $rec = $probe.recommendation
        if ($rec) {
            if (-not $PSBoundParameters.ContainsKey("Tier") -and $rec.PSObject.Properties["tier"] -and $rec.tier) { $Tier = [string]$rec.tier }
            if (-not $PSBoundParameters.ContainsKey("WslMemoryGb") -and $rec.PSObject.Properties["wsl_memory_gb"] -and $rec.wsl_memory_gb) { $WslMemoryGb = [int]$rec.wsl_memory_gb }
            if (-not $PSBoundParameters.ContainsKey("LowRamMode") -and $rec.PSObject.Properties["low_ram_mode"] -and $null -ne $rec.low_ram_mode) { $LowRamMode = [switch]::new([bool]$rec.low_ram_mode) }
            if (-not $PSBoundParameters.ContainsKey("ComfyFlags") -and $rec.PSObject.Properties["comfyui_flags"] -and $null -ne $rec.comfyui_flags) { $ComfyFlags = [string]$rec.comfyui_flags }
            if (-not $PSBoundParameters.ContainsKey("RagEmbedModel") -and $rec.PSObject.Properties["ollama_embed_model"] -and $rec.ollama_embed_model) { $RagEmbedModel = [string]$rec.ollama_embed_model }
            if (-not $PSBoundParameters.ContainsKey("VoiceModelId") -and $rec.PSObject.Properties["voice_model_id"] -and $null -ne $rec.voice_model_id) { $VoiceModelId = [string]$rec.voice_model_id }
            if (-not $PSBoundParameters.ContainsKey("PytorchCudaIndex") -and $rec.PSObject.Properties["pytorch_cuda_index"]) { $PytorchCudaIndex = [string]$rec.pytorch_cuda_index }
            if (-not $PSBoundParameters.ContainsKey("UseSageAttention") -and $rec.PSObject.Properties["use_sage_attention"] -and $null -ne $rec.use_sage_attention) { $UseSageAttention = [bool]$rec.use_sage_attention }
            if ($rec.PSObject.Properties["recommended_comfyui_pipelines"] -and $rec.recommended_comfyui_pipelines) {
                $probeRecPipelines = @($rec.recommended_comfyui_pipelines)
            }
            if ($rec.PSObject.Properties["blocked_modules"] -and $null -ne $rec.blocked_modules) {
                $probeBlockedModules = @(Get-BlockedModuleNames -BlockedObj $rec.blocked_modules)
            }
            if ($rec.PSObject.Properties["threads"] -and $rec.threads) {
                if (-not $PSBoundParameters.ContainsKey("RerankerThreads") -and $rec.threads.PSObject.Properties["reranker"] -and $rec.threads.reranker) { $RerankerThreads = [int]$rec.threads.reranker }
                if (-not $PSBoundParameters.ContainsKey("WhisperThreads") -and $rec.threads.PSObject.Properties["whisper"] -and $rec.threads.whisper) { $WhisperThreads = [int]$rec.threads.whisper }
                if (-not $PSBoundParameters.ContainsKey("DoclingThreads") -and $rec.threads.PSObject.Properties["docling"] -and $rec.threads.docling) { $DoclingThreads = [int]$rec.threads.docling }
                if (-not $PSBoundParameters.ContainsKey("PiperThreads") -and $rec.threads.PSObject.Properties["piper"] -and $rec.threads.piper) { $PiperThreads = [int]$rec.threads.piper }
            }
        }
        if ($probe.gpu -and $probe.gpu.nvidia -and (-not $PSBoundParameters.ContainsKey("CudaVersion")) -and $probe.gpu.nvidia.PSObject.Properties["cuda_version"] -and $null -ne $probe.gpu.nvidia.cuda_version) {
            $CudaVersion = [double]$probe.gpu.nvidia.cuda_version
        }
        if ($probe.network) {
            if (-not $PSBoundParameters.ContainsKey("LanIp")) {
                $LanIp = if ($probe.network.ip) { [string]$probe.network.ip } else { "" }
            }
            if (-not $PSBoundParameters.ContainsKey("LanSubnet") -and $probe.network.subnet_cidr) { $LanSubnet = [string]$probe.network.subnet_cidr }
        }
    } catch {}
}

# Day-2 preservation: overlay unbound parameters from existing stack.config.json (skipped when -RefreshFromProbe is set)
$existingManifestPath = Join-Path $RootDir "stack.config.json"
if ((-not $RefreshFromProbe) -and (Test-Path -LiteralPath $existingManifestPath)) {
    try {
        $prevCfg = Get-Content -LiteralPath $existingManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $PSBoundParameters.ContainsKey("Modules") -and $prevCfg.PSObject.Properties["modules"] -and $prevCfg.modules) { $Modules = @($prevCfg.modules) }
        if (-not $PSBoundParameters.ContainsKey("Tier") -and $prevCfg.tier) { $Tier = [string]$prevCfg.tier }
        if (-not $PSBoundParameters.ContainsKey("ChatModels") -and $prevCfg.PSObject.Properties["chat_models"] -and $prevCfg.chat_models) { $ChatModels = @($prevCfg.chat_models) }
        if (-not $PSBoundParameters.ContainsKey("VoiceLanguages") -and $prevCfg.PSObject.Properties["voice_languages"] -and $prevCfg.voice_languages) { $VoiceLanguages = @($prevCfg.voice_languages) }
        if (-not $PSBoundParameters.ContainsKey("ComfyPipelines") -and $prevCfg.PSObject.Properties["comfyui_pipelines"] -and $prevCfg.comfyui_pipelines) { $ComfyPipelines = @($prevCfg.comfyui_pipelines) }
        if (-not $PSBoundParameters.ContainsKey("WebUiPort") -and $prevCfg.PSObject.Properties["webui_port"] -and $prevCfg.webui_port) { $WebUiPort = [int]$prevCfg.webui_port }
        if (-not $PSBoundParameters.ContainsKey("Hostname") -and $prevCfg.PSObject.Properties["hostname"] -and $prevCfg.hostname) { $Hostname = [string]$prevCfg.hostname }
        if (-not $PSBoundParameters.ContainsKey("RagEmbedModel") -and $prevCfg.PSObject.Properties["rag_embed_model"] -and $prevCfg.rag_embed_model) { $RagEmbedModel = [string]$prevCfg.rag_embed_model }
        if (-not $PSBoundParameters.ContainsKey("VoiceModelId") -and $prevCfg.PSObject.Properties["voice_model_id"] -and $null -ne $prevCfg.voice_model_id) { $VoiceModelId = [string]$prevCfg.voice_model_id }
        if (-not $PSBoundParameters.ContainsKey("LanIp") -and $prevCfg.PSObject.Properties["lan_ip"] -and $prevCfg.lan_ip) { $LanIp = [string]$prevCfg.lan_ip }
        if (-not $PSBoundParameters.ContainsKey("LanSubnet") -and $prevCfg.PSObject.Properties["lan_subnet"] -and $prevCfg.lan_subnet) { $LanSubnet = [string]$prevCfg.lan_subnet }
        if (-not $PSBoundParameters.ContainsKey("WslMemoryGb") -and $prevCfg.PSObject.Properties["wsl_memory_gb"] -and $prevCfg.wsl_memory_gb) { $WslMemoryGb = [int]$prevCfg.wsl_memory_gb }
        if (-not $PSBoundParameters.ContainsKey("LowRamMode") -and $prevCfg.PSObject.Properties["low_ram_mode"] -and $null -ne $prevCfg.low_ram_mode) { $LowRamMode = [switch]::new([bool]$prevCfg.low_ram_mode) }
        if (-not $PSBoundParameters.ContainsKey("ComfyFlags") -and $prevCfg.PSObject.Properties["comfyui_flags"] -and $null -ne $prevCfg.comfyui_flags) { $ComfyFlags = [string]$prevCfg.comfyui_flags }
        if (-not $PSBoundParameters.ContainsKey("CudaVersion") -and $prevCfg.PSObject.Properties["cuda_version"] -and $null -ne $prevCfg.cuda_version) { $CudaVersion = [double]$prevCfg.cuda_version }
        if (-not $PSBoundParameters.ContainsKey("PytorchCudaIndex") -and $prevCfg.PSObject.Properties["pytorch_cuda_index"] -and $null -ne $prevCfg.pytorch_cuda_index) { $PytorchCudaIndex = [string]$prevCfg.pytorch_cuda_index }
        if (-not $PSBoundParameters.ContainsKey("UseSageAttention") -and $prevCfg.PSObject.Properties["use_sage_attention"] -and $null -ne $prevCfg.use_sage_attention) { $UseSageAttention = [bool]$prevCfg.use_sage_attention }
    } catch {}
}

function New-RandomHex([int]$NumBytes) {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $buf = New-Object byte[] $NumBytes
        $rng.GetBytes($buf)
        return ([BitConverter]::ToString($buf) -replace '-', '').ToLowerInvariant()
    } finally {
        $rng.Dispose()
    }
}

function Merge-WslConfigContent {
    param(
        [string]$ExistingContent = "",
        [int]$MemoryGb = 8,
        [int]$SwapGb = 4
    )
    $desiredMem = "${MemoryGb}GB"
    $desiredSwap = "${SwapGb}GB"

    if ([string]::IsNullOrWhiteSpace($ExistingContent)) {
        return "[wsl2]`nmemory=$desiredMem`nswap=$desiredSwap`nautoMemoryReclaim=gradual`n"
    }

    $lines = ($ExistingContent -replace "`r`n", "`n") -split "`n"
    $out = New-Object System.Collections.Generic.List[string]
    $inWsl2 = $false
    $sawWsl2 = $false
    $hasMem = $false
    $hasSwap = $false
    $hasReclaim = $false

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*\[([^\]]+)\]\s*$') {
            if ($inWsl2) {
                if (-not $hasMem) { $out.Add("memory=$desiredMem"); $hasMem = $true }
                if (-not $hasSwap) { $out.Add("swap=$desiredSwap"); $hasSwap = $true }
                if (-not $hasReclaim) { $out.Add("autoMemoryReclaim=gradual"); $hasReclaim = $true }
            }
            $secName = $Matches[1].Trim().ToLowerInvariant()
            $inWsl2 = ($secName -eq "wsl2")
            if ($inWsl2) { $sawWsl2 = $true }
            $out.Add($line)
            continue
        }
        if ($inWsl2) {
            if ($line -match '^\s*memory\s*=\s*(\d+(?:\.\d+)?)\s*(GiB|GB|G|MiB|MB|M)(?:\s*#.*)?$') {
                $rawNum = [double]::Parse($Matches[1], [System.Globalization.CultureInfo]::InvariantCulture)
                $unit = $Matches[2].ToUpperInvariant()
                $existingGb = if ($unit.StartsWith("M")) { $rawNum / 1024.0 } else { $rawNum }
                $finalVal = if ($existingGb -ge $MemoryGb) { $existingGb } else { [double]$MemoryGb }
                $finalStr = $finalVal.ToString("0.##", [System.Globalization.CultureInfo]::InvariantCulture)
                $out.Add("memory=${finalStr}GB")
                $hasMem = $true
                continue
            }
            if ($line -match '^\s*swap\s*=') {
                $out.Add($line)
                $hasSwap = $true
                continue
            }
            if ($line -match '^\s*autoMemoryReclaim\s*=') {
                $out.Add($line)
                $hasReclaim = $true
                continue
            }
        }
        $out.Add($line)
    }

    while ($out.Count -gt 0 -and [string]::IsNullOrWhiteSpace($out[$out.Count - 1])) {
        $out.RemoveAt($out.Count - 1)
    }

    if (-not $sawWsl2) {
        if ($out.Count -gt 0) { $out.Add("") }
        $out.Add("[wsl2]")
        $out.Add("memory=$desiredMem")
        $out.Add("swap=$desiredSwap")
        $out.Add("autoMemoryReclaim=gradual")
    } elseif ($inWsl2) {
        if (-not $hasMem) { $out.Add("memory=$desiredMem") }
        if (-not $hasSwap) { $out.Add("swap=$desiredSwap") }
        if (-not $hasReclaim) { $out.Add("autoMemoryReclaim=gradual") }
    }

    return (($out -join "`n") + "`n")
}

# Normalize module list and CSV parameters (handles both string[] and quoted CSV strings)
$modList = New-Object System.Collections.Generic.List[string]
foreach ($m in (Split-CsvParam -Values $Modules)) { $modList.Add($m) }
if (-not $modList.Contains("core")) { $modList.Insert(0, "core") }
if ($LanMode -and -not $modList.Contains("lan-https")) { $modList.Add("lan-https") }
$finalModules = $modList.ToArray()
$lanEnabled = ($finalModules -contains "lan-https")
$activeProfiles = @(Get-ComposeProfilesFromModules -Modules $finalModules)

# Enforce hardware compatibility from probe.json unless -ForceIncompatible is passed
if ((-not $ForceIncompatible) -and $probeBlockedModules.Count -gt 0) {
    $conflicts = @($finalModules | Where-Object { $probeBlockedModules -contains $_ })
    if ($conflicts.Count -gt 0) {
        throw "Selected module(s) '$($conflicts -join ', ')' are blocked for this hardware tier ($Tier) by probe.json. Remove them or pass -ForceIncompatible to override."
    }
}

# Check WSL2 container memory budget against VM + swap
$memBudget = Get-MemoryBudget -Modules $finalModules -WslMemoryGb $WslMemoryGb -SwapGb 4 -LowRamMode ([bool]$LowRamMode)
if ($memBudget.exceeds_vm_plus_swap -and (-not $ForceIncompatible)) {
    throw "Container memory limits ($($memBudget.sum_limits_mib) MiB) exceed WSL2 VM + swap ($($memBudget.wsl_memory_mib + $memBudget.wsl_swap_mib) MiB). Disable some modules, increase -WslMemoryGb, or pass -ForceIncompatible."
} elseif ($memBudget.exceeds_vm) {
    Write-Warning $memBudget.message
}

# Fail fast if LAN HTTPS is enabled without a valid LAN IP
if ($lanEnabled -and [string]::IsNullOrWhiteSpace($LanIp)) {
    throw "lan-https module is enabled but no LAN IP was detected or provided. Pass -LanIp <your-lan-ip> -LanSubnet <cidr> or remove lan-https."
}

$paths = Resolve-AiStackPaths -RootDir $RootDir
$dockerDir = $paths.DockerDir
$envFile = $paths.EnvFile

if (-not (Test-Path -LiteralPath $dockerDir)) {
    New-Item -ItemType Directory -Path $dockerDir -Force | Out-Null
}

# Preserve existing non-placeholder secrets when updating an existing install
$existingEnv = if ($PreserveExistingSecrets -and (Test-Path -LiteralPath $envFile)) {
    Read-DotEnvFile -EnvPath $envFile
} else {
    @{}
}

function Get-OrCreateSecret([hashtable]$Map, [string]$Key, [int]$Bytes) {
    if ($Map.ContainsKey($Key)) {
        $v = [string]$Map[$Key]
        if (-not [string]::IsNullOrWhiteSpace($v) -and $v -notmatch '^(?:REPLACE_WITH_|CHANGE_ME)') {
            return $v
        }
    }
    return (New-RandomHex $Bytes)
}

$webuiSecret = Get-OrCreateSecret $existingEnv "WEBUI_SECRET_KEY" 16
$jupyterToken = Get-OrCreateSecret $existingEnv "JUPYTER_TOKEN" 24
$llamaApiKey = Get-OrCreateSecret $existingEnv "LLAMA_SERVER_API_KEY" 24

$corsOrigins = if ($lanEnabled) {
    "https://localhost:${WebUiPort};https://127.0.0.1:${WebUiPort};https://${LanIp}:${WebUiPort};https://${Hostname}:${WebUiPort}"
} else {
    "http://localhost:${WebUiPort};http://127.0.0.1:${WebUiPort}"
}

$voiceLangList = @(Split-CsvParam -Values $VoiceLanguages)
$voiceLangCsv = if ($voiceLangList.Count -gt 0) { $voiceLangList -join "," } else { "en" }

$resolvedPipelines = @(if ($finalModules -contains "media") {
    Split-CsvParam -Values $ComfyPipelines
})
if (($finalModules -contains "media") -and $resolvedPipelines.Count -eq 0) {
    if ($probeRecPipelines.Count -gt 0) {
        $resolvedPipelines = @($probeRecPipelines)
    } elseif ($Tier -eq "T2" -or $LowRamMode) {
        $resolvedPipelines = @("z-image-gguf", "chroma")
    } else {
        $resolvedPipelines = @("z-image", "chroma", "qwen-edit", "wan-video")
    }
}
$pipelinesCsv = $resolvedPipelines -join ","
$filterVoices = "true"

$hasRag = ($finalModules -contains "rag")
$hasSearch = ($finalModules -contains "search")
$hasHeavy = ($finalModules -contains "heavy-llm")
$hasVoice = ($finalModules -contains "voice")
$hasMedia = ($finalModules -contains "media")
$hasSandbox = ($finalModules -contains "sandbox")
$hasImgGen = ($hasMedia -and (@($resolvedPipelines | Where-Object { $_ -in @("z-image", "z-image-gguf", "chroma") })).Count -gt 0)
$hasImgEdit = ($hasMedia -and ($resolvedPipelines -contains "qwen-edit"))
$hasVidGen = ($hasMedia -and ($resolvedPipelines -contains "wan-video"))

# Step 20: finalize chat_models (CLI -> existing stack.config.json -> tier chat list filtered by VRAM +0.5 / RAM +2)
$normChatModels = @(Split-CsvParam -Values $ChatModels -PreserveCase)
if ($normChatModels.Count -eq 0) {
    $catalogPathInit = Join-Path (Split-Path -Parent $PSScriptRoot) "skills\local-ai-workstation\references\model-catalog.json"
    if (Test-Path -LiteralPath $catalogPathInit) {
        try {
            $catInit = Get-Content -LiteralPath $catalogPathInit -Raw -Encoding UTF8 | ConvertFrom-Json
            $tierCfgInit = $catInit.ollama.tiers.$Tier
            if ($tierCfgInit -and $tierCfgInit.chat) {
                $effVramGb = if ($probe -and $probe.gpu -and $probe.gpu.nvidia -and $probe.gpu.nvidia.present) {
                    [math]::Round([double]$probe.gpu.nvidia.vram_total_mib / 1024.0)
                } else {
                    switch ($Tier) { "T0" { 0 } "T1" { 6 } "T2" { 8 } "T3" { 12 } "T4" { 16 } "T5" { 24 } default { 12 } }
                }
                $effRamGb = if ($probe -and $probe.ram -and $probe.ram.total_gib) {
                    [int]$probe.ram.total_gib
                } else {
                    switch ($Tier) { "T0" { 16 } "T1" { 16 } "T2" { 16 } "T3" { 32 } "T4" { 32 } "T5" { 32 } default { 16 } }
                }
                $vBound = $effVramGb + 0.5
                $rBound = $effRamGb + 2
                $filtered = New-Object System.Collections.Generic.List[string]
                foreach ($cand in @($tierCfgInit.chat)) {
                    $cEntry = $catInit.ollama.models | Where-Object { $_.tag -eq [string]$cand } | Select-Object -First 1
                    if ($null -eq $cEntry -or (([double]$cEntry.min_vram_gb -le $vBound) -and ([int]$cEntry.min_ram_gb -le $rBound))) {
                        $filtered.Add([string]$cand)
                    }
                }
                $normChatModels = $filtered.ToArray()
            }
        } catch {}
    }
}
$chatModelsCsv = $normChatModels -join ","

$envLines = @(
    "# Generated by Init-StackConfig.ps1 (do not commit this file)",
    "WEBUI_SECRET_KEY=$webuiSecret",
    "JUPYTER_TOKEN=$jupyterToken",
    "LLAMA_SERVER_API_KEY=$llamaApiKey",
    "",
    "# Modular stack selection",
    "AI_STACK_MODULES=$($finalModules -join ',')",
    "COMPOSE_PROFILES=$($activeProfiles -join ',')",
    "COMFYUI_PIPELINES=$pipelinesCsv",
    "CHAT_MODELS=$chatModelsCsv",
    "VOICE_LANGUAGES=$voiceLangCsv",
    "VOICE_MODEL_ID=$(if ($hasVoice) { $VoiceModelId } else { '' })",
    "TTS_FILTER_AVAILABLE_VOICES=$filterVoices",
    "RAG_EMBEDDING_MODEL=$(if ($hasRag) { $RagEmbedModel } else { '' })",
    "ENABLE_RAG_HYBRID_SEARCH=$(if ($hasRag -and (-not $LowRamMode)) { 'True' } else { 'False' })",
    "RAG_RERANKING_MODEL=$(if ($hasRag -and (-not $LowRamMode)) { 'BAAI/bge-reranker-v2-m3' } else { '' })",
    "ENABLE_HEAVY_LLM=$(if ($hasHeavy) { 'True' } else { 'False' })",
    "CONTENT_EXTRACTION_ENGINE=$(if ($hasRag) { 'docling' } else { '' })",
    "RAG_EMBEDDING_ENGINE=$(if ($hasRag) { 'ollama' } else { '' })",
    "ENABLE_SEARCH=$(if ($hasSearch) { 'True' } else { 'False' })",
    "AUDIO_STT_ENGINE=$(if ($hasVoice) { 'openai' } else { '' })",
    "AUDIO_TTS_ENGINE=$(if ($hasVoice) { 'openai' } else { '' })",
    "ENABLE_SANDBOX=$(if ($hasSandbox) { 'True' } else { 'False' })",
    "ENABLE_IMAGE_GEN=$(if ($hasImgGen) { 'True' } else { 'False' })",
    "ENABLE_IMAGE_EDIT=$(if ($hasImgEdit) { 'True' } else { 'False' })",
    "ENABLE_VIDEO_GEN=$(if ($hasVidGen) { 'True' } else { 'False' })",
    "LOW_RAM_MODE=$(if ($LowRamMode) { 'true' } else { 'false' })",
    "WEBUI_PORT=$WebUiPort",
    "LAN_IP=$LanIp",
    "CORS_ALLOW_ORIGIN=$corsOrigins",
    "RERANKER_THREADS=$RerankerThreads",
    "WHISPER_THREADS=$WhisperThreads",
    "DOCLING_THREADS=$DoclingThreads",
    "PIPER_THREADS=$PiperThreads"
)
if (-not [string]::IsNullOrWhiteSpace($ComfyFlags)) {
    $envLines += "COMFYUI_FLAGS=$ComfyFlags"
}

# Preserve any user-defined / non-owned keys in a dedicated # User settings block.
$ownedEnvKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ln in $envLines) {
    if ($ln -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=') {
        [void]$ownedEnvKeys.Add($Matches[1])
    }
}
$preservedUserLines = New-Object System.Collections.Generic.List[string]
if (Test-Path -LiteralPath $envFile) {
    $rawPrevEnv = Get-Content -LiteralPath $envFile -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($prevLn in @($rawPrevEnv)) {
        $tr = $prevLn.Trim()
        if ([string]::IsNullOrWhiteSpace($tr) -or $tr.StartsWith("#")) { continue }
        if ($tr -match '^([A-Za-z_][A-Za-z0-9_]*)\s*=') {
            $kName = $Matches[1]
            if (-not $ownedEnvKeys.Contains($kName)) {
                $preservedUserLines.Add($prevLn)
            }
        }
    }
}
if ($preservedUserLines.Count -gt 0) {
    $envLines += ""
    $envLines += "# User settings"
    foreach ($ul in $preservedUserLines) { $envLines += $ul }
}
Write-Utf8NoBomLf -Path $envFile -Content (($envLines -join "`n") + "`n")

# Caddyfile (when lan-https enabled; matches Caddyfile.example global options & security headers)
if ($lanEnabled) {
    $caddyPath = Join-Path $dockerDir "Caddyfile"
    $caddyContent = @"
# Generated by Init-StackConfig.ps1
{
	auto_https disable_redirects
	default_sni ${LanIp}
}

https://localhost:${WebUiPort}, https://127.0.0.1:${WebUiPort}, https://${LanIp}:${WebUiPort}, https://${Hostname}:${WebUiPort} {
	tls internal

	header {
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		Referrer-Policy "strict-origin-when-cross-origin"
		Permissions-Policy "geolocation=(), payment=(), usb=()"
		-Server
	}

	reverse_proxy open-webui:8080 {
		flush_interval -1
	}
}
"@
    [void](Write-ManagedConfigFile -RootDir $RootDir -Path $caddyPath -Content $caddyContent)
}

# SearXNG settings.yml (when search enabled)
if ($finalModules -contains "search") {
    $searxDir = Join-Path $dockerDir "searxng"
    $searxPath = Join-Path $searxDir "settings.yml"
    $searxExample = Join-Path $searxDir "settings.yml.example"
    $searxSecret = New-RandomHex 32
    if ($PreserveExistingSecrets -and (Test-Path -LiteralPath $searxPath)) {
        $prevSearx = Get-Content -LiteralPath $searxPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($prevSearx -match '(?m)^\s*secret_key\s*:\s*["'']?([a-fA-F0-9]{32,})["'']?') {
            $searxSecret = $Matches[1]
        }
    }
    if (Test-Path -LiteralPath $searxExample) {
        $tpl = Get-Content -LiteralPath $searxExample -Raw -Encoding UTF8
        $tpl = [regex]::Replace($tpl, '(?m)^(\s*secret_key\s*:\s*).*$', "`$1`"$searxSecret`"")
        [void](Write-ManagedConfigFile -RootDir $RootDir -Path $searxPath -Content $tpl)
    } else {
        $minimalSearx = @"
use_default_settings: true
server:
  secret_key: "$searxSecret"
  limiter: false
  image_proxy: false
search:
  formats:
    - html
    - json
"@
        [void](Write-ManagedConfigFile -RootDir $RootDir -Path $searxPath -Content $minimalSearx)
    }
}

# llama-server presets.ini (when heavy-llm enabled)
if ($finalModules -contains "heavy-llm") {
    $llamaDir = $paths.LlamaDir
    $presetsPath = Join-Path $llamaDir "presets.ini"
    $nCpuMoe16 = switch ($Tier) {
        "T5" { 0 }
        "T4" { 14 }
        default { 23 }
    }
    $nCpuMoe32 = switch ($Tier) {
        "T5" { 4 }
        "T4" { 16 }
        default { 24 }
    }
    $modelsRoot = Join-Path $RootDir "models\Qwen4-35B-A3B-UD-IQ4_XS"
    $presetsContent = @"
# Generated by Init-StackConfig.ps1 (tier=$Tier)
version = 1

[*]
sleep-idle-seconds = 300
flash-attn = on
cache-type-k = q8_0
cache-type-v = q8_0
parallel = 1
jinja = true

[qwen4-35b-a3b]
model = $modelsRoot\UD-IQ4_XS\Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf
mmproj = $modelsRoot\mmproj-F16.gguf
mmproj-device = none
fit = off
n-gpu-layers = 99
n-cpu-moe = $nCpuMoe16
load-mode = mmap
lazy-mode = on
override-tensor = per_layer_token_embd=CPU
spec-type = draft-mtp
spec-draft-n-max = 3
ubatch-size = 512
batch-size = 2048
ctx-size = 16384
threads = $RerankerThreads
threads-batch = $([math]::Max($RerankerThreads, $RerankerThreads + 2))
temp = 0.6
top-p = 0.95
top-k = 20

[qwen4-35b-a3b-32k]
model = $modelsRoot\UD-IQ4_XS\Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf
mmproj = $modelsRoot\mmproj-F16.gguf
mmproj-device = none
fit = off
n-gpu-layers = 99
n-cpu-moe = $nCpuMoe32
load-mode = mmap
lazy-mode = on
override-tensor = per_layer_token_embd=CPU
spec-type = draft-mtp
spec-draft-n-max = 3
ubatch-size = 512
batch-size = 2048
ctx-size = 32768
threads = $RerankerThreads
threads-batch = $([math]::Max($RerankerThreads, $RerankerThreads + 2))
temp = 0.6
top-p = 0.95
top-k = 20
"@
    [void](Write-ManagedConfigFile -RootDir $RootDir -Path $presetsPath -Content $presetsContent)
}

# Safely merge .wslconfig (write .ai-stack-original ONCE so repeated runs never lose the original)
if (-not $SkipWslConfig) {
    $targetWsl = if ([string]::IsNullOrWhiteSpace($WslConfigPath)) { Join-Path $env:USERPROFILE ".wslconfig" } else { $WslConfigPath }
    $origBackupPath = "$targetWsl.ai-stack-original"
    $wslStatePath = Join-Path $RootDir "state\wslconfig-backup.json"
    $existingWsl = ""
    $wslExisted = Test-Path -LiteralPath $targetWsl
    if ($wslExisted) {
        $existingWsl = Get-Content -LiteralPath $targetWsl -Raw -Encoding UTF8
    }
    $backupMeta = $null
    if (Test-Path -LiteralPath $wslStatePath) {
        try { $backupMeta = Get-Content -LiteralPath $wslStatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
    }
    if ($null -eq $backupMeta) {
        if ($wslExisted -and (-not (Test-Path -LiteralPath $origBackupPath))) {
            Copy-Item -LiteralPath $targetWsl -Destination $origBackupPath -Force
        }
        $backupMeta = [ordered]@{
            schema_version      = 1
            created_at          = (Get-Date -Format "o")
            existed             = $wslExisted
            target_path         = $targetWsl
            backup_path         = $(if ($wslExisted) { $origBackupPath } else { "" })
            last_written_sha256 = ""
        }
    }
    $mergedWsl = Merge-WslConfigContent -ExistingContent $existingWsl -MemoryGb $WslMemoryGb -SwapGb 4
    Write-Utf8NoBomLf -Path $targetWsl -Content $mergedWsl
    $writtenSha = (Get-FileHash -LiteralPath $targetWsl -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($backupMeta -is [System.Collections.IDictionary]) {
        $backupMeta["last_written_sha256"] = $writtenSha
    } else {
        $backupMeta | Add-Member -NotePropertyName "last_written_sha256" -NotePropertyValue $writtenSha -Force
    }
    Write-Utf8NoBomLf -Path $wslStatePath -Content (($backupMeta | ConvertTo-Json -Depth 4) + "`n")
}

# Warn if user selected tool-dependent modules but none of their chosen chat models support tool calling
if ($normChatModels.Count -gt 0 -and ($hasSearch -or $hasSandbox -or $hasMedia)) {
    $catalogPath = Join-Path (Split-Path -Parent $PSScriptRoot) "skills\local-ai-workstation\references\model-catalog.json"
    if (Test-Path -LiteralPath $catalogPath) {
        try {
            $cat = Get-Content -LiteralPath $catalogPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $anyToolCapable = $false
            $anyCatalogMatch = $false
            foreach ($cm in $normChatModels) {
                $entry = $cat.ollama.models | Where-Object { $_.tag -eq $cm } | Select-Object -First 1
                if ($entry) {
                    $anyCatalogMatch = $true
                    if ($entry.capabilities -contains "tools") { $anyToolCapable = $true }
                }
            }
            if ($anyCatalogMatch -and -not $anyToolCapable) {
                Write-Warning "None of the selected ChatModels ($($normChatModels -join ', ')) support native tool calling, which is required for search/sandbox/media tools. Consider adding a tool-capable model (e.g. qwen3.5:9b, gemma4:e4b, or qwen3:8b)."
            }
        } catch {
            Write-Warning "Could not validate tool-calling capabilities against model-catalog.json: $($_.Exception.Message)"
        }
    }
}

# Write stack.config.json (non-secret state manifest for Day-2 upgrades/diagnostics)
$repoStackVersion = Get-RepoStackVersion -RootDir $RootDir
$configManifest = [ordered]@{
    schema_version     = 1
    stack_version      = $repoStackVersion
    updated_at         = (Get-Date -Format "o")
    root_dir           = $RootDir
    tier               = $Tier
    modules            = $finalModules
    compose_profiles   = $activeProfiles
    chat_models        = $normChatModels
    cuda_version       = $CudaVersion
    pytorch_cuda_index = $PytorchCudaIndex
    use_sage_attention = $UseSageAttention
    comfyui_flags      = $ComfyFlags
    lan_enabled        = $lanEnabled
    lan_ip          = $LanIp
    lan_subnet      = $LanSubnet
    hostname        = $Hostname
    webui_port      = $WebUiPort
    voice_languages = @($voiceLangCsv -split ',')
    comfyui_pipelines = if ($pipelinesCsv) { @($pipelinesCsv -split ',') } else { @() }
    rag_embed_model = $RagEmbedModel
    voice_model_id  = $VoiceModelId
    wsl_memory_gb   = $WslMemoryGb
    low_ram_mode    = [bool]$LowRamMode
}
$manifestPath = Join-Path $RootDir "stack.config.json"
Write-Utf8NoBomLf -Path $manifestPath -Content (($configManifest | ConvertTo-Json -Depth 5) + "`n")

if (-not $SkipState) {
    Set-InstallState -RootDir $RootDir -Stage "config_initialized" -Data @{
        tier    = $Tier
        modules = $finalModules
    }
}

# Optional Desktop shortcuts
if ($CreateShortcuts) {
    $desktop = Get-DesktopPath
    if (-not [string]::IsNullOrWhiteSpace($desktop)) {
        $wsh = New-Object -ComObject WScript.Shell
        $startScript = Join-Path $RootDir "scripts\Start-AI-Stack.ps1"
        $stopScript = Join-Path $RootDir "scripts\Stop-AI-Stack.ps1"
        foreach ($sc in @(
            @{ Name = "Start AI Stack.lnk"; Target = $startScript; Desc = "Start Local AI Workstation" },
            @{ Name = "Stop AI Stack.lnk";  Target = $stopScript;  Desc = "Stop Local AI Workstation and free VRAM/RAM" }
        )) {
            $lnk = $wsh.CreateShortcut((Join-Path $desktop $sc.Name))
            $lnk.TargetPath = "powershell.exe"
            $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$($sc.Target)`""
            $lnk.WorkingDirectory = $RootDir
            $lnk.Description = $sc.Desc
            $lnk.Save()
        }
        Write-Host "[OK] Created Desktop shortcuts (Start AI Stack, Stop AI Stack)" -ForegroundColor Green
    } else {
        Write-Host "[INFO] Desktop folder path is empty; skipping Desktop shortcut creation." -ForegroundColor DarkGray
    }
}

Write-Host "[OK] Initialized stack configuration in $RootDir (modules: $($finalModules -join ', '), secrets generated/preserved without printing)." -ForegroundColor Green
