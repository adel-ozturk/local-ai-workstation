<#
.SYNOPSIS
    Resumable, catalog-driven asset downloader and installer for enabled local-ai-workstation modules.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-ModuleAssets.ps1 -RootDir C:\AI -DryRun -Json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RootDir,

    [string]$CatalogPath = "",

    [string]$Tier = "",

    [string[]]$Modules = @(),

    [string[]]$ChatModels = @(),

    [string]$RagEmbedModel = "",

    [string[]]$VoiceLanguages = @(),

    [string[]]$ComfyPipelines = @(),

    [string]$PytorchCudaIndex = "https://download.pytorch.org/whl/cu130",

    [double]$CudaVersion = 13.0,

    [bool]$UseSageAttention = $true,

    [switch]$DryRun,

    [switch]$Json,

    [switch]$IgnoreDiskCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force
Update-SessionPath

$paths = Resolve-AiStackPaths -RootDir $RootDir
if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
    $CatalogPath = Join-Path $RootDir "skills\local-ai-workstation\references\model-catalog.json"
}
if (-not (Test-Path -LiteralPath $CatalogPath)) {
    throw "model-catalog.json not found at $CatalogPath"
}
$catalog = Get-Content -LiteralPath $CatalogPath -Raw -Encoding UTF8 | ConvertFrom-Json

# Load stack.config.json defaults if present; fail fast if missing and no explicit -Modules/-Tier were provided
$manifestPath = Join-Path $RootDir "stack.config.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    if ((-not $PSBoundParameters.ContainsKey("Modules")) -and (-not $PSBoundParameters.ContainsKey("Tier"))) {
        throw "stack.config.json not found at $manifestPath. Run scripts\Setup-AI-Workstation.ps1 -Phase plan (or scripts\Init-StackConfig.ps1) first so hardware/CUDA settings are initialized."
    }
} else {
    $cfg = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($Modules.Count -eq 0 -and $cfg.modules) { $Modules = @($cfg.modules) }
    if ([string]::IsNullOrWhiteSpace($Tier) -and $cfg.tier) { $Tier = [string]$cfg.tier }
    if ($ChatModels.Count -eq 0 -and $cfg.PSObject.Properties["chat_models"] -and $cfg.chat_models) { $ChatModels = @($cfg.chat_models) }
    if ([string]::IsNullOrWhiteSpace($RagEmbedModel) -and $cfg.PSObject.Properties["rag_embed_model"] -and $cfg.rag_embed_model) { $RagEmbedModel = [string]$cfg.rag_embed_model }
    if ($VoiceLanguages.Count -eq 0 -and $cfg.voice_languages) { $VoiceLanguages = @($cfg.voice_languages) }
    if ($ComfyPipelines.Count -eq 0 -and $cfg.comfyui_pipelines) { $ComfyPipelines = @($cfg.comfyui_pipelines) }
    if (-not $PSBoundParameters.ContainsKey("CudaVersion") -and $cfg.PSObject.Properties["cuda_version"] -and $cfg.cuda_version) { $CudaVersion = [double]$cfg.cuda_version }
    if (-not $PSBoundParameters.ContainsKey("PytorchCudaIndex") -and $cfg.PSObject.Properties["pytorch_cuda_index"] -and $cfg.pytorch_cuda_index) { $PytorchCudaIndex = [string]$cfg.pytorch_cuda_index }
    if (-not $PSBoundParameters.ContainsKey("UseSageAttention") -and $cfg.PSObject.Properties["use_sage_attention"] -and $null -ne $cfg.use_sage_attention) { $UseSageAttention = [bool]$cfg.use_sage_attention }
}
$Modules = @(Split-CsvParam -Values $Modules)
$ChatModels = @(Split-CsvParam -Values $ChatModels -PreserveCase)
$VoiceLanguages = @(Split-CsvParam -Values $VoiceLanguages)
$ComfyPipelines = @(Split-CsvParam -Values $ComfyPipelines)
if ($Modules.Count -eq 0) { $Modules = @("core") }
if ([string]::IsNullOrWhiteSpace($Tier)) { $Tier = "T3" }
if ($VoiceLanguages.Count -eq 0) { $VoiceLanguages = @("en") }

$plannedDownloads = New-Object System.Collections.Generic.List[object]
$plannedOllama = New-Object System.Collections.Generic.List[string]
$extraVoicesEntries = [ordered]@{}
$script:TotalDownloadGb = 0.0

function Get-OllamaTagSizeGb([string]$Tag) {
    $candidates = @($Tag)
    if ($Tag -notlike "*:*") { $candidates += "${Tag}:latest" }
    elseif ($Tag -like "*:latest") { $candidates += ($Tag -replace ':latest$', '') }
    if ($catalog.ollama.PSObject.Properties["models"]) {
        foreach ($m in $catalog.ollama.models) {
            if ($candidates -contains $m.tag) { return [double]$m.size_gb }
        }
    }
    if ($catalog.ollama.PSObject.Properties["embeddings"]) {
        foreach ($e in $catalog.ollama.embeddings) {
            if ($candidates -contains $e.tag) { return [double]$e.size_gb }
        }
    }
    return 5.0
}

function Resolve-ModelfilePath([string]$RelPath) {
    if ([string]::IsNullOrWhiteSpace($RelPath)) { return "" }
    $p1 = Join-Path $RootDir $RelPath
    if (Test-Path -LiteralPath $p1) { return $p1 }
    $leaf = Split-Path -Leaf $RelPath
    $p2 = Join-Path $RootDir $leaf
    if (Test-Path -LiteralPath $p2) { return $p2 }
    return ""
}

function Invoke-ResumableDownload {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,

        [Parameter(Mandatory = $true)]
        [string]$DestPath,

        [double]$SizeGb = 0.0,

        [long]$ExpectedMinBytes = 1024
    )
    if ((Test-Path -LiteralPath $DestPath) -and ((Get-Item -LiteralPath $DestPath).Length -ge $ExpectedMinBytes)) {
        if (-not $Json) { Write-Host "[SKIP] Already present: $DestPath" -ForegroundColor DarkGray }
        return
    }
    $script:TotalDownloadGb += $SizeGb
    $plannedDownloads.Add(@{ url = $Url; dest = $DestPath; size_gb = $SizeGb })
    if ($DryRun) {
        if (-not $Json) { Write-Host "[DRY-RUN] Download ($SizeGb GB) $Url -> $DestPath" -ForegroundColor DarkCyan }
        return
    }
    $parent = Split-Path -Parent $DestPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $partPath = "$DestPath.part"
    $curlArgs = @("-fL", "--retry", "3", "--retry-delay", "5", "-C", "-", "-o", $partPath)
    if (-not [string]::IsNullOrWhiteSpace($env:HF_TOKEN)) {
        $curlArgs += @("-H", "Authorization: Bearer $($env:HF_TOKEN)")
    }
    $curlArgs += $Url
    Write-Host "[GET]  $Url -> $DestPath" -ForegroundColor Yellow
    & curl.exe @curlArgs
    if ($LASTEXITCODE -in @(22, 33) -and (Test-Path -LiteralPath $partPath)) {
        Write-Host "[WARN] curl resume error (exit $LASTEXITCODE) on $partPath; deleting partial file and retrying fresh..." -ForegroundColor Yellow
        Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue
        $freshArgs = @("-fL", "--retry", "3", "--retry-delay", "5", "-o", $partPath)
        if (-not [string]::IsNullOrWhiteSpace($env:HF_TOKEN)) {
            $freshArgs += @("-H", "Authorization: Bearer $($env:HF_TOKEN)")
        }
        $freshArgs += $Url
        & curl.exe @freshArgs
    }
    if ($LASTEXITCODE -ne 0) {
        throw "Download failed (curl exit $LASTEXITCODE) for $Url. If this is a gated HuggingFace repo, set HF_TOKEN and retry."
    }
    Move-Item -LiteralPath $partPath -Destination $DestPath -Force
    Write-Host "[OK]   Saved $DestPath" -ForegroundColor Green
}

if (-not $Json) {
    Write-Host "=== Module Asset Installer (Tier=$Tier, Modules=$($Modules -join ', '), DryRun=$DryRun) ===" -ForegroundColor Cyan
}

# Pre-download disk space check on real runs (abort early unless -IgnoreDiskCheck)
$rootDrive = ([System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($RootDir))).TrimEnd('\')
$cFreeGb = try { [math]::Round(([System.IO.DriveInfo]::new("C:")).AvailableFreeSpace / 1GB, 1) } catch { 0.0 }
$rFreeGb = try { [math]::Round(([System.IO.DriveInfo]::new($rootDrive)).AvailableFreeSpace / 1GB, 1) } catch { 0.0 }
$estCDockerGb = 11.0
if ($Modules -contains "rag") { $estCDockerGb += 5.0 }
if ($Modules -contains "voice") { $estCDockerGb += 4.0 }
if ($Modules -contains "search") { $estCDockerGb += 1.0 }
if ($Modules -contains "sandbox") { $estCDockerGb += 2.5 }
if ($Modules -contains "lan-https") { $estCDockerGb += 0.2 }
$estCDockerGb = [math]::Round($estCDockerGb, 1)

if (-not $DryRun -and -not $IgnoreDiskCheck) {
    $preEstGb = 0.0
    $tcPre = $catalog.ollama.tiers.$Tier
    if (-not $tcPre) { $tcPre = $catalog.ollama.tiers.T3 }
    $installedOllamaTags = @()
    if (Get-Command ollama -ErrorAction SilentlyContinue) {
        $prevEapOl = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $olRaw = @(& ollama list 2>$null | Select-Object -Skip 1)
            if ($LASTEXITCODE -eq 0) {
                $installedOllamaTags = @($olRaw | ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $_ })
            }
        } catch {} finally {
            $ErrorActionPreference = $prevEapOl
        }
    }
    $preTags = New-Object System.Collections.Generic.List[string]
    if ($ChatModels.Count -gt 0) { foreach ($m in $ChatModels) { if ($m) { [void]$preTags.Add([string]$m) } } }
    else { foreach ($m in @($tcPre.chat)) { if ($m) { [void]$preTags.Add([string]$m) } } }
    if ($Modules -contains "rag") {
        $et = if (-not [string]::IsNullOrWhiteSpace($RagEmbedModel)) { $RagEmbedModel } else { [string]$tcPre.embed }
        if ($et) { [void]$preTags.Add($et) }
    }
    if ($Modules -contains "voice" -and $tcPre.voice_base) { [void]$preTags.Add([string]$tcPre.voice_base) }
    foreach ($t in ($preTags | Select-Object -Unique)) {
        $normT = if ($t -like "*:*") { $t } else { "${t}:latest" }
        if (($installedOllamaTags -notcontains $t) -and ($installedOllamaTags -notcontains $normT)) {
            $preEstGb += (Get-OllamaTagSizeGb $t)
        }
    }
    if ($Modules -contains "voice") {
        $piperDirPre = Join-Path $paths.DockerDir "tts-router\models"
        foreach ($ve in $catalog.piper_voices) {
            if ($VoiceLanguages -notcontains $ve.lang) { continue }
            if ($ve.source -eq "manual_or_community" -or [string]::IsNullOrWhiteSpace($ve.onnx_url)) { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $piperDirPre $ve.file))) {
                $preEstGb += if ($ve.size_gb) { [double]$ve.size_gb } else { 0.08 }
            }
        }
    }
    if ($Modules -contains "heavy-llm" -and $catalog.heavy_llm) {
        if (-not (Test-Path -LiteralPath (Join-Path $paths.LlamaDir "llama-server.exe"))) {
            $cudaPkgPre = if ($CudaVersion -ge 13.5) { $catalog.heavy_llm.cuda_13_5 } else { $catalog.heavy_llm.cuda_12_4 }
            $preEstGb += ([double]$cudaPkgPre.size_gb + 0.1)
        }
        foreach ($a in $catalog.heavy_llm.qwen4_35b_a3b) {
            if (-not (Test-Path -LiteralPath (Join-Path $RootDir $a.rel_path))) { $preEstGb += [double]$a.size_gb }
        }
    }
    if ($Modules -contains "media") {
        if (-not (Test-Path -LiteralPath (Join-Path $paths.ComfyDir ".venv_deps_installed"))) { $preEstGb += 7.0 }
        foreach ($pidItem in $ComfyPipelines) {
            $pc = $catalog.comfyui_pipelines.$pidItem
            if ($pc) {
                foreach ($a in $pc.assets) {
                    if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $paths.ComfyDir "models") $a.rel_path))) { $preEstGb += [double]$a.size_gb }
                }
            }
        }
    }
    $sameDriveAsC = ($rootDrive -ieq "C:")
    $diskOkPre = if ($sameDriveAsC) {
        $cFreeGb -ge ($preEstGb + $estCDockerGb + 5.0)
    } else {
        ($rFreeGb -ge ($preEstGb + 5.0)) -and ($cFreeGb -ge $estCDockerGb)
    }
    if (-not $diskOkPre) {
        if ($sameDriveAsC) {
            throw "Insufficient disk space on C:. Installing onto C: requires ~$([math]::Round($preEstGb + $estCDockerGb + 5.0, 1)) GB total free ($([math]::Round($preEstGb, 1)) GB models + $estCDockerGb GB Docker + 5 GB headroom), have $cFreeGb GB. Free up space, choose another drive, or pass -IgnoreDiskCheck."
        }
        throw "Insufficient disk space. Need ~$([math]::Round($preEstGb + 5.0, 1)) GB free on $rootDrive (have $rFreeGb GB) and ~$estCDockerGb GB free on C: (have $cFreeGb GB). Free up space, pick fewer modules/pipelines, or pass -IgnoreDiskCheck."
    }
}

# 1. Ollama models for core / rag / voice
$tierCfg = $catalog.ollama.tiers.$Tier
if (-not $tierCfg) { $tierCfg = $catalog.ollama.tiers.T3 }
$ollamaPulls = New-Object System.Collections.Generic.List[string]
if ($ChatModels.Count -gt 0) {
    foreach ($m in $ChatModels) { if ($m) { [void]$ollamaPulls.Add([string]$m) } }
} else {
    foreach ($m in @($tierCfg.chat)) { if ($m) { [void]$ollamaPulls.Add([string]$m) } }
}
if ($Modules -contains "rag") {
    $embedTag = if (-not [string]::IsNullOrWhiteSpace($RagEmbedModel)) { $RagEmbedModel } else { [string]$tierCfg.embed }
    if ($embedTag) { [void]$ollamaPulls.Add($embedTag) }
}
if ($Modules -contains "voice" -and $tierCfg.voice_base) { [void]$ollamaPulls.Add([string]$tierCfg.voice_base) }

if (-not $DryRun -and $ollamaPulls.Count -gt 0) {
    $ollamaUp = $false
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:11434/api/version" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
        if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400) { $ollamaUp = $true }
    } catch {}
    if (-not $ollamaUp) {
        Write-Host "[INFO] Starting Ollama before pulling models..." -ForegroundColor Yellow
        $userOllamaEnv = @{}
        foreach ($uk in @("OLLAMA_HOST","OLLAMA_MODELS","OLLAMA_FLASH_ATTENTION","OLLAMA_KV_CACHE_TYPE","OLLAMA_GPU_OVERHEAD","OLLAMA_CONTEXT_LENGTH","OLLAMA_MAX_LOADED_MODELS","OLLAMA_NUM_PARALLEL","OLLAMA_KEEP_ALIVE","OLLAMA_NOHISTORY")) {
            $uv = [Environment]::GetEnvironmentVariable($uk, "User")
            if (-not [string]::IsNullOrWhiteSpace($uv)) { $userOllamaEnv[$uk] = $uv }
        }
        if (-not $userOllamaEnv.ContainsKey("OLLAMA_HOST")) { $userOllamaEnv["OLLAMA_HOST"] = "0.0.0.0:11434" }
        $ollamaApp = "$env:LOCALAPPDATA\Programs\Ollama\ollama app.exe"
        Invoke-WithScopedEnv -SetEnv $userOllamaEnv -ScriptBlock {
            if (Test-Path -LiteralPath $ollamaApp) { Start-Process -FilePath $ollamaApp -WindowStyle Minimized }
            elseif (Get-Command ollama -ErrorAction SilentlyContinue) { Start-Process -FilePath "ollama" -ArgumentList "serve" -WindowStyle Hidden }
        }
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 1
            try {
                $r = Invoke-WebRequest -Uri "http://127.0.0.1:11434/api/version" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
                if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400) { $ollamaUp = $true; break }
            } catch {}
        }
        if (-not $ollamaUp) { throw "Ollama did not start on 127.0.0.1:11434 within 30s." }
    }
}

foreach ($tag in ($ollamaPulls | Select-Object -Unique)) {
    $plannedOllama.Add($tag)
    $script:TotalDownloadGb += (Get-OllamaTagSizeGb $tag)
    if ($DryRun) {
        if (-not $Json) { Write-Host "[DRY-RUN] ollama pull $tag ($(Get-OllamaTagSizeGb $tag) GB)" -ForegroundColor DarkCyan }
    } else {
        Write-Host "[PULL] ollama pull $tag" -ForegroundColor Yellow
        & ollama pull $tag
        if ($LASTEXITCODE -ne 0) { throw "ollama pull failed for $tag" }
    }
}

# Custom Modelfiles
if ($Modules -contains "voice" -and $tierCfg.voice_modelfile) {
    $mfPath = Resolve-ModelfilePath ([string]$tierCfg.voice_modelfile)
    $voiceAlias = if ($Tier -eq "T1") { "gemma4-voice:e2b" } else { "gemma4-voice:e4b" }
    if ($mfPath) {
        if ($DryRun) {
            if (-not $Json) { Write-Host "[DRY-RUN] ollama create $voiceAlias -f $mfPath" -ForegroundColor DarkCyan }
        } else {
            & ollama create $voiceAlias -f $mfPath
            if ($LASTEXITCODE -ne 0) { throw "ollama create $voiceAlias failed" }
        }
    }
}
if ($tierCfg.long_context_modelfile -and ($ollamaPulls -contains "qwen3.5:9b")) {
    $lcPath = Resolve-ModelfilePath ([string]$tierCfg.long_context_modelfile)
    if ($lcPath) {
        if ($DryRun) {
            if (-not $Json) { Write-Host "[DRY-RUN] ollama create qwen3.5:9b-64k -f $lcPath" -ForegroundColor DarkCyan }
        } else {
            & ollama create qwen3.5:9b-64k -f $lcPath
            if ($LASTEXITCODE -ne 0) { throw "ollama create qwen3.5:9b-64k failed" }
        }
    }
}

# 2. Voice: Piper ONNX models for selected languages
if ($Modules -contains "voice") {
    $piperDir = Join-Path $paths.DockerDir "tts-router\models"
    foreach ($voiceEntry in $catalog.piper_voices) {
        if ($VoiceLanguages -notcontains $voiceEntry.lang) { continue }
        if ($voiceEntry.source -eq "manual_or_community" -or [string]::IsNullOrWhiteSpace($voiceEntry.onnx_url)) {
            if (-not $Json) { Write-Host "[NOTE] Optional voice $($voiceEntry.id) has no direct upstream URL; skipping (fallback active)." -ForegroundColor DarkGray }
            continue
        }
        $sz = if ($voiceEntry.size_gb) { [double]$voiceEntry.size_gb } else { 0.08 }
        Invoke-ResumableDownload -Url $voiceEntry.onnx_url -DestPath (Join-Path $piperDir $voiceEntry.file) -SizeGb $sz -ExpectedMinBytes 1000000
        if ($voiceEntry.json_url) {
            Invoke-ResumableDownload -Url $voiceEntry.json_url -DestPath (Join-Path $piperDir "$($voiceEntry.file).json") -SizeGb 0.0 -ExpectedMinBytes 100
        }
        if ($voiceEntry.PSObject.Properties["builtin_in_router"] -and (-not [bool]$voiceEntry.builtin_in_router)) {
            $extraVoicesEntries[[string]$voiceEntry.id] = [ordered]@{
                file = [string]$voiceEntry.file
                lang = [string]$voiceEntry.lang
                name = if ($voiceEntry.PSObject.Properties["display_name"] -and $voiceEntry.display_name) { [string]$voiceEntry.display_name } else { "$($voiceEntry.lang.ToUpper()) - $($voiceEntry.id)" }
            }
        }
    }
    if ($extraVoicesEntries.Count -gt 0 -and -not $DryRun) {
        $voicesJsonPath = Join-Path $piperDir "voices.json"
        $mergedVoices = [ordered]@{}
        if (Test-Path -LiteralPath $voicesJsonPath) {
            try {
                $existingObj = Get-Content -LiteralPath $voicesJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($p in $existingObj.PSObject.Properties) { $mergedVoices[$p.Name] = $p.Value }
            } catch {}
        }
        foreach ($vk in $extraVoicesEntries.Keys) { $mergedVoices[$vk] = $extraVoicesEntries[$vk] }
        Write-Utf8NoBomLf -Path $voicesJsonPath -Content (($mergedVoices | ConvertTo-Json -Depth 4) + "`n")
    }
}

# 3. Heavy LLM: llama-server Windows CUDA binary + cudart + Qwen4-35B-A3B GGUF
if ($Modules -contains "heavy-llm" -and $catalog.heavy_llm) {
    $llamaDir = $paths.LlamaDir
    $cudaPkg = if ($CudaVersion -ge 13.5) { $catalog.heavy_llm.cuda_13_5 } else { $catalog.heavy_llm.cuda_12_4 }
    $llamaExe = Join-Path $llamaDir "llama-server.exe"
    if (-not (Test-Path -LiteralPath $llamaExe)) {
        $binZip = Join-Path $llamaDir "llama-server-cuda.zip"
        $rtZip = Join-Path $llamaDir "cudart-cuda.zip"
        Invoke-ResumableDownload -Url $cudaPkg.bin_url -DestPath $binZip -SizeGb ([double]$cudaPkg.size_gb) -ExpectedMinBytes 1000000
        Invoke-ResumableDownload -Url $cudaPkg.cudart_url -DestPath $rtZip -SizeGb 0.1 -ExpectedMinBytes 1000000
        if (-not $DryRun) {
            Expand-Archive -LiteralPath $binZip -DestinationPath $llamaDir -Force
            Expand-Archive -LiteralPath $rtZip -DestinationPath $llamaDir -Force
            Remove-Item -LiteralPath $binZip, $rtZip -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $llamaExe)) {
                throw "Expected llama-server.exe not found at $llamaExe after extracting $binZip."
            }
        }
    }
    foreach ($asset in $catalog.heavy_llm.qwen4_35b_a3b) {
        $dest = Join-Path $RootDir $asset.rel_path
        Invoke-ResumableDownload -Url $asset.url -DestPath $dest -SizeGb ([double]$asset.size_gb) -ExpectedMinBytes 1000000
    }
}

# 4. Media: ComfyUI runtime (into ComfyUI-app on repo clones) + ollama_vram_guard + selected pipeline weights
if ($Modules -contains "media") {
    if ([string]::IsNullOrWhiteSpace($PytorchCudaIndex)) {
        throw "NVIDIA driver supports CUDA < 12.4 (pytorch_cuda_index is empty). Update your NVIDIA driver before installing ComfyUI."
    }
    $comfyDir = $paths.ComfyDir
    $venvDoneMarker = Join-Path $comfyDir ".venv_deps_installed"
    if (-not (Test-Path -LiteralPath $venvDoneMarker)) {
        $script:TotalDownloadGb += 7.0 # PyTorch + CUDA wheels + ComfyUI dependencies
    }
    if (-not $DryRun) {
        if (-not (Test-Path -LiteralPath (Join-Path $comfyDir "main.py"))) {
            & git clone https://github.com/comfyanonymous/ComfyUI.git $comfyDir
            if ($LASTEXITCODE -ne 0) { throw "git clone ComfyUI failed into $comfyDir" }
            & git -C $comfyDir checkout $catalog.comfyui_runtime.comfyui_commit
            if ($LASTEXITCODE -ne 0) { throw "git checkout ComfyUI commit failed" }
        }
        # Copy ollama_vram_guard custom node from tracked repo folder into ComfyUI runtime
        $srcGuard = Join-Path $RootDir "comfyui\custom_nodes\ollama_vram_guard\__init__.py"
        $dstGuard = Join-Path $comfyDir "custom_nodes\ollama_vram_guard\__init__.py"
        if ((Test-Path -LiteralPath $srcGuard) -and ($srcGuard -ine $dstGuard)) {
            $guardParent = Split-Path -Parent $dstGuard
            if (-not (Test-Path -LiteralPath $guardParent)) { New-Item -ItemType Directory -Path $guardParent -Force | Out-Null }
            Copy-Item -LiteralPath $srcGuard -Destination $dstGuard -Force
        }
        $ggufDir = Join-Path $comfyDir "custom_nodes\ComfyUI-GGUF"
        if (-not (Test-Path -LiteralPath (Join-Path $ggufDir ".git"))) {
            if (Test-Path -LiteralPath $ggufDir) { Remove-Item -LiteralPath $ggufDir -Recurse -Force -ErrorAction SilentlyContinue }
            & git clone https://github.com/city96/ComfyUI-GGUF.git $ggufDir
            if ($LASTEXITCODE -ne 0) { throw "git clone ComfyUI-GGUF failed" }
            & git -C $ggufDir checkout $catalog.comfyui_runtime.gguf_commit
            if ($LASTEXITCODE -ne 0) { throw "git checkout ComfyUI-GGUF commit failed" }
        }
        if ($ComfyPipelines -contains "wan-video") {
            $mmDir = Join-Path $comfyDir "custom_nodes\ComfyUI-MMAudio"
            if (-not (Test-Path -LiteralPath (Join-Path $mmDir ".git"))) {
                if (Test-Path -LiteralPath $mmDir) { Remove-Item -LiteralPath $mmDir -Recurse -Force -ErrorAction SilentlyContinue }
                & git clone https://github.com/kijai/ComfyUI-MMAudio.git $mmDir
                if ($LASTEXITCODE -ne 0) { throw "git clone ComfyUI-MMAudio failed" }
                & git -C $mmDir checkout $catalog.comfyui_runtime.mmaudio_commit
                if ($LASTEXITCODE -ne 0) { throw "git checkout ComfyUI-MMAudio commit failed" }
            }
        }
        $venvPy = Join-Path $comfyDir ".venv\Scripts\python.exe"
        if (-not (Test-Path -LiteralPath $venvDoneMarker)) {
            if (-not (Test-Path -LiteralPath $venvPy)) {
                & uv venv --python 3.12 (Join-Path $comfyDir ".venv")
                if ($LASTEXITCODE -ne 0) { throw "uv venv failed" }
            }
            if ($PytorchCudaIndex -like "*cu130") {
                & uv pip install --python $venvPy --index-url $PytorchCudaIndex torch==2.14.1 torchvision==0.29.1 torchaudio==2.11.0
            } else {
                & uv pip install --python $venvPy --index-url $PytorchCudaIndex torch torchvision torchaudio
            }
            if ($LASTEXITCODE -ne 0) { throw "uv pip install torch failed (index=$PytorchCudaIndex)" }
            & uv pip install --python $venvPy -r (Join-Path $comfyDir "requirements.txt")
            if ($LASTEXITCODE -ne 0) { throw "uv pip install ComfyUI requirements failed" }
            & uv pip install --python $venvPy -r (Join-Path $ggufDir "requirements.txt")
            if ($LASTEXITCODE -ne 0) { throw "uv pip install ComfyUI-GGUF requirements failed" }
            if ($UseSageAttention) {
                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = "Continue"
                $sageOk = $false
                try {
                    & uv pip install --python $venvPy triton-windows==3.9.0.post30 sageattention==1.0.6
                    & $venvPy -c "import sageattention" *> $null
                    $sageOk = ($LASTEXITCODE -eq 0)
                } catch {
                    $sageOk = $false
                } finally {
                    $ErrorActionPreference = $prevEap
                }
                if (-not $sageOk) {
                    Write-Host "[WARN] sageattention smoke test failed; stripping --use-sage-attention from .env and stack.config.json so ComfyUI uses PyTorch SDPA." -ForegroundColor Yellow
                    if (Test-Path -LiteralPath $paths.EnvFile) {
                        $rawEnv = Get-Content -LiteralPath $paths.EnvFile -Raw -Encoding UTF8
                        $patchedEnv = $rawEnv -replace '\s*--use-sage-attention\b', ''
                        Write-Utf8NoBomLf -Path $paths.EnvFile -Content $patchedEnv
                    }
                    if (Test-Path -LiteralPath $manifestPath) {
                        try {
                            $mObj = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                            $mObj.use_sage_attention = $false
                            if ($mObj.PSObject.Properties["comfyui_flags"] -and $mObj.comfyui_flags) {
                                $mObj.comfyui_flags = ([string]$mObj.comfyui_flags -replace '\s*--use-sage-attention\b', '').Trim()
                            }
                            Write-Utf8NoBomLf -Path $manifestPath -Content (($mObj | ConvertTo-Json -Depth 5) + "`n")
                        } catch {}
                    }
                }
            }
            & $venvPy -c "import torch; assert torch.cuda.is_available(), 'CUDA unavailable'"
            if ($LASTEXITCODE -ne 0) { throw "PyTorch CUDA smoke test failed in ComfyUI venv." }
            Write-Utf8NoBomLf -Path $venvDoneMarker -Content "ok`n"
        }
        # Install ComfyUI-MMAudio Python deps even on Day-2 additions when venv already existed
        if ($ComfyPipelines -contains "wan-video") {
            $mmMarker = Join-Path $comfyDir ".mmaudio_deps_installed"
            $mmReq = Join-Path $comfyDir "custom_nodes\ComfyUI-MMAudio\requirements.txt"
            if ((Test-Path -LiteralPath $mmReq) -and (-not (Test-Path -LiteralPath $mmMarker))) {
                & uv pip install --python $venvPy -r $mmReq
                if ($LASTEXITCODE -ne 0) { throw "uv pip install ComfyUI-MMAudio requirements failed" }
                Write-Utf8NoBomLf -Path $mmMarker -Content "ok`n"
            }
        }
    } else {
        if (-not $Json) {
            Write-Host "[DRY-RUN] ComfyUI setup in $comfyDir (PyTorch=$PytorchCudaIndex, SageAttention=$UseSageAttention, Pipelines=$($ComfyPipelines -join ','))" -ForegroundColor DarkCyan
        }
    }

    foreach ($pipeId in $ComfyPipelines) {
        $pipeCfg = $catalog.comfyui_pipelines.$pipeId
        if (-not $pipeCfg) {
            if (-not $Json) { Write-Host "[WARN] Unknown ComfyUI pipeline: $pipeId" -ForegroundColor Yellow }
            continue
        }
        foreach ($asset in $pipeCfg.assets) {
            $dest = Join-Path (Join-Path $comfyDir "models") $asset.rel_path
            $minBytes = if ($asset.rel_path -like "*.json") { 50 } else { 1000000 }
            Invoke-ResumableDownload -Url $asset.url -DestPath $dest -SizeGb ([double]$asset.size_gb) -ExpectedMinBytes $minBytes
        }
    }
}

# Disk preflight summary (reuses $rootDrive, $cFreeGb, $rFreeGb, $estCDockerGb computed above)
$totalGb = [math]::Round($script:TotalDownloadGb, 2)
$sameDriveAsCSummary = ($rootDrive -ieq "C:")
$enoughDiskSummary = if ($sameDriveAsCSummary) {
    $cFreeGb -ge ($totalGb + $estCDockerGb + 5.0)
} else {
    ($rFreeGb -ge ($totalGb + 5.0)) -and ($cFreeGb -ge $estCDockerGb)
}

if (-not $DryRun) {
    Set-InstallState -RootDir $RootDir -Stage "assets_installed" -Data @{
        tier      = $Tier
        modules   = $Modules
        pipelines = $ComfyPipelines
    }
}

if ($Json) {
    [ordered]@{
        dry_run                   = [bool]$DryRun
        tier                      = $Tier
        modules                   = $Modules
        cuda_version              = $CudaVersion
        pytorch_cuda_index        = $PytorchCudaIndex
        use_sage_attention        = $UseSageAttention
        comfyui_dir               = $paths.ComfyDir
        ollama_pulls              = $plannedOllama.ToArray()
        extra_voices_json_entries = @($extraVoicesEntries.Keys)
        download_count            = $plannedDownloads.Count
        total_download_gb         = $totalGb
        estimated_c_docker_gb     = $estCDockerGb
        same_drive_as_c           = $sameDriveAsCSummary
        c_free_gb                 = $cFreeGb
        root_free_gb              = $rFreeGb
        enough_disk_space         = $enoughDiskSummary
    } | ConvertTo-Json -Depth 5
} else {
    Write-Host "[OK] Asset installation phase complete (DryRun=$DryRun, PlannedDownload=${totalGb} GB, EstCDocker=${estCDockerGb} GB, RootFree=${rFreeGb} GB, CFree=${cFreeGb} GB)." -ForegroundColor Green
}
