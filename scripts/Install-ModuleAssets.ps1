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

    [switch]$IgnoreDiskCheck,

    [switch]$ReplaceMismatched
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
    if ($VoiceLanguages.Count -eq 0 -and $cfg.PSObject.Properties["voice_languages"] -and $cfg.voice_languages) { $VoiceLanguages = @($cfg.voice_languages) }
    if ($ComfyPipelines.Count -eq 0 -and $cfg.PSObject.Properties["comfyui_pipelines"] -and $cfg.comfyui_pipelines) { $ComfyPipelines = @($cfg.comfyui_pipelines) }
    if (-not $PSBoundParameters.ContainsKey("CudaVersion") -and $cfg.PSObject.Properties["cuda_version"] -and $null -ne $cfg.cuda_version) { $CudaVersion = [double]$cfg.cuda_version }
    if (-not $PSBoundParameters.ContainsKey("PytorchCudaIndex") -and $cfg.PSObject.Properties["pytorch_cuda_index"] -and $null -ne $cfg.pytorch_cuda_index) { $PytorchCudaIndex = [string]$cfg.pytorch_cuda_index }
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
$plannedDownloadKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$plannedOllama = New-Object System.Collections.Generic.List[string]
$plannedOllamaToPull = New-Object System.Collections.Generic.List[string]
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

$manifestFile = Join-Path $RootDir "state\asset-manifest.json"
$legacyManifestFile = Join-Path $RootDir "asset-manifest.json"
if ((-not (Test-Path -LiteralPath $manifestFile)) -and (Test-Path -LiteralPath $legacyManifestFile)) {
    $manifestDir = Split-Path -Parent $manifestFile
    if (-not (Test-Path -LiteralPath $manifestDir)) { New-Item -ItemType Directory -Path $manifestDir -Force | Out-Null }
    Copy-Item -LiteralPath $legacyManifestFile -Destination $manifestFile -Force
}

function Get-AssetManifest {
    param([string]$ManifestPath)
    $map = @{}
    if (-not [string]::IsNullOrWhiteSpace($ManifestPath) -and (Test-Path -LiteralPath $ManifestPath)) {
        try {
            $raw = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($raw -and $raw.PSObject.Properties["files"] -and $raw.files) {
                foreach ($p in $raw.files.PSObject.Properties) {
                    $map[$p.Name] = @{
                        size_bytes = [long]$p.Value.size_bytes
                        mtime_utc  = [string]$p.Value.mtime_utc
                        sha256     = [string]$p.Value.sha256
                    }
                }
            }
        } catch {}
    }
    return $map
}

function Save-AssetManifest {
    param(
        [string]$ManifestPath,
        [hashtable]$Manifest
    )
    if ([string]::IsNullOrWhiteSpace($ManifestPath)) { return }
    $obj = [ordered]@{
        schema_version = 1
        updated_at     = (Get-Date -Format "o")
        files          = $Manifest
    }
    Write-Utf8NoBomLf -Path $ManifestPath -Content (($obj | ConvertTo-Json -Depth 5) + "`n")
}

function Test-AssetFileIntegrity {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [long]$ExpectedSizeBytes = 0,

        [string]$ExpectedSha256 = "",

        [hashtable]$Manifest = $null
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return @{ Exists = $false; Valid = $false; Mismatched = $false; Cached = $false }
    }
    $item = Get-Item -LiteralPath $Path
    $actualSize = [long]$item.Length
    $mtimeUtc = $item.LastWriteTimeUtc.ToString("o")
    $normPath = [System.IO.Path]::GetFullPath($Path)
    $expHash = if ($ExpectedSha256) { $ExpectedSha256.Trim().ToLowerInvariant() } else { "" }

    if ($ExpectedSizeBytes -gt 0 -and $actualSize -ne $ExpectedSizeBytes) {
        return @{ Exists = $true; Valid = $false; Mismatched = $true; Cached = $false; ActualSize = $actualSize; ActualSha256 = "" }
    }
    if ($expHash) {
        if ($null -ne $Manifest -and $Manifest.ContainsKey($normPath)) {
            $rec = $Manifest[$normPath]
            if ([long]$rec.size_bytes -eq $actualSize -and [string]$rec.mtime_utc -eq $mtimeUtc -and ([string]$rec.sha256).ToLowerInvariant() -eq $expHash) {
                return @{ Exists = $true; Valid = $true; Mismatched = $false; Cached = $true; ActualSize = $actualSize; ActualSha256 = $expHash }
            }
        }
        $actualHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $expHash) {
            return @{ Exists = $true; Valid = $false; Mismatched = $true; Cached = $false; ActualSize = $actualSize; ActualSha256 = $actualHash }
        }
        if ($null -ne $Manifest) {
            $Manifest[$normPath] = @{ size_bytes = $actualSize; mtime_utc = $mtimeUtc; sha256 = $actualHash }
        }
        return @{ Exists = $true; Valid = $true; Mismatched = $false; Cached = $false; ActualSize = $actualSize; ActualSha256 = $actualHash }
    }
    return @{ Exists = $true; Valid = $true; Mismatched = $false; Cached = $false; ActualSize = $actualSize; ActualSha256 = "" }
}

$assetManifest = Get-AssetManifest -ManifestPath $manifestFile

function Add-PlannedDownload {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,

        [Parameter(Mandatory = $true)]
        [string]$DestPath,

        [double]$SizeGb = 0.0,

        [long]$ExpectedMinBytes = 1024,

        [long]$ExpectedSizeBytes = 0,

        [string]$ExpectedSha256 = ""
    )
    $normKey = [System.IO.Path]::GetFullPath($DestPath)
    if (-not $plannedDownloadKeys.Add($normKey)) {
        return
    }
    if (Test-Path -LiteralPath $DestPath) {
        if ($ExpectedSha256 -or $ExpectedSizeBytes -gt 0) {
            $chk = Test-AssetFileIntegrity -Path $DestPath -ExpectedSizeBytes $ExpectedSizeBytes -ExpectedSha256 $ExpectedSha256 -Manifest $assetManifest
            if ($chk.Valid) {
                if (-not $DryRun -and -not $Json) { Write-Host "[SKIP] Already verified: $DestPath" -ForegroundColor DarkGray }
                return
            }
            if (-not $DryRun -and -not $ReplaceMismatched) {
                throw "Existing file '$DestPath' failed integrity check (size=$($chk.ActualSize), expected_size=$ExpectedSizeBytes, sha256=$($chk.ActualSha256), expected_sha256=$ExpectedSha256). Pass -ReplaceMismatched to replace it."
            }
        } elseif ((Get-Item -LiteralPath $DestPath).Length -ge $ExpectedMinBytes) {
            if (-not $DryRun -and -not $Json) { Write-Host "[SKIP] Already present: $DestPath" -ForegroundColor DarkGray }
            return
        }
    }
    $script:TotalDownloadGb += $SizeGb
    $plannedDownloads.Add(@{
        url        = $Url
        dest       = $DestPath
        size_gb    = $SizeGb
        min_bytes  = $ExpectedMinBytes
        size_bytes = $ExpectedSizeBytes
        sha256     = $ExpectedSha256
    })
    if ($DryRun -and -not $Json) {
        Write-Host "[DRY-RUN] Download ($SizeGb GB) $Url -> $DestPath" -ForegroundColor DarkCyan
    }
}

function Invoke-CurlWithOptionalHfAuth {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$CurlArgs,

        [Parameter(Mandatory = $true)]
        [string]$Url
    )
    $isHfUrl = ($Url -like "https://huggingface.co/*")
    if ($isHfUrl -and -not [string]::IsNullOrWhiteSpace($env:HF_TOKEN)) {
        $safeTok = $env:HF_TOKEN.Trim() -replace '[\r\n]', '' -replace '\\', '\\' -replace '"', '\"'
        "header = `"Authorization: Bearer $safeTok`"" | & curl.exe -K - @CurlArgs
    } else {
        & curl.exe @CurlArgs
    }
}

function Invoke-ResumableDownload {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,

        [Parameter(Mandatory = $true)]
        [string]$DestPath,

        [long]$ExpectedMinBytes = 1024,

        [long]$ExpectedSizeBytes = 0,

        [string]$ExpectedSha256 = "",

        [hashtable]$Manifest = $null,

        [string]$ManifestPath = "",

        [switch]$ReplaceMismatchedFile,

        [scriptblock]$DownloaderScriptBlock = $null
    )
    if (Test-Path -LiteralPath $DestPath) {
        if ($ExpectedSha256 -or $ExpectedSizeBytes -gt 0) {
            $chk = Test-AssetFileIntegrity -Path $DestPath -ExpectedSizeBytes $ExpectedSizeBytes -ExpectedSha256 $ExpectedSha256 -Manifest $Manifest
            if ($chk.Valid) {
                if (-not $chk.Cached -and $ManifestPath) { Save-AssetManifest -ManifestPath $ManifestPath -Manifest $Manifest }
                return
            }
            if (-not $ReplaceMismatchedFile) {
                throw "Existing file '$DestPath' failed integrity check (size=$($chk.ActualSize), expected_size=$ExpectedSizeBytes). Pass -ReplaceMismatched to replace it."
            }
            Remove-Item -LiteralPath $DestPath -Force
        } elseif ((Get-Item -LiteralPath $DestPath).Length -ge $ExpectedMinBytes) {
            return
        }
    }
    $parent = Split-Path -Parent $DestPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $partPath = "$DestPath.part"
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $resume = ($attempt -eq 1)
        if ($null -ne $DownloaderScriptBlock) {
            & $DownloaderScriptBlock $Url $partPath $resume
        } else {
            $curlArgs = if ($resume) {
                @("-fL", "--retry", "3", "--retry-delay", "5", "-C", "-", "-o", $partPath, $Url)
            } else {
                @("-fL", "--retry", "3", "--retry-delay", "5", "-o", $partPath, $Url)
            }
            Write-Host "[GET]  $Url -> $DestPath (attempt $attempt)" -ForegroundColor Yellow
            Invoke-CurlWithOptionalHfAuth -CurlArgs $curlArgs -Url $Url
            if ($resume -and $LASTEXITCODE -in @(22, 33) -and (Test-Path -LiteralPath $partPath)) {
                Write-Host "[WARN] curl resume error (exit $LASTEXITCODE) on $partPath; deleting partial file and retrying fresh..." -ForegroundColor Yellow
                Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue
                $freshArgs = @("-fL", "--retry", "3", "--retry-delay", "5", "-o", $partPath, $Url)
                Invoke-CurlWithOptionalHfAuth -CurlArgs $freshArgs -Url $Url
            }
            if ($LASTEXITCODE -ne 0) {
                throw "Download failed (curl exit $LASTEXITCODE) for $Url. If this is a gated HuggingFace repo, set HF_TOKEN and retry."
            }
        }

        if ($ExpectedSha256 -or $ExpectedSizeBytes -gt 0) {
            $partChk = Test-AssetFileIntegrity -Path $partPath -ExpectedSizeBytes $ExpectedSizeBytes -ExpectedSha256 $ExpectedSha256
            if ($partChk.Valid) {
                break
            }
            Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue
            if ($attempt -eq 1) {
                Write-Host "[WARN] Checksum/size mismatch on $partPath; deleting and retrying once from scratch..." -ForegroundColor Yellow
                continue
            }
            throw "Integrity verification failed after retry for $Url (expected size=$ExpectedSizeBytes sha256=$ExpectedSha256, got size=$($partChk.ActualSize) sha256=$($partChk.ActualSha256))."
        } else {
            break
        }
    }
    Move-Item -LiteralPath $partPath -Destination $DestPath -Force
    if ($null -ne $Manifest) {
        [void](Test-AssetFileIntegrity -Path $DestPath -ExpectedSizeBytes $ExpectedSizeBytes -ExpectedSha256 $ExpectedSha256 -Manifest $Manifest)
        if ($ManifestPath) { Save-AssetManifest -ManifestPath $ManifestPath -Manifest $Manifest }
    }
    Write-Host "[OK]   Verified & saved $DestPath" -ForegroundColor Green
}

if (-not $Json) {
    Write-Host "=== Module Asset Installer (Tier=$Tier, Modules=$($Modules -join ', '), DryRun=$DryRun) ===" -ForegroundColor Cyan
}

# === Unified, deduplicated planning phase (single source of truth for disk preflight, -DryRun, and execution) ===

# 1. Ollama tags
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

$installedOllamaTags = @()
if (-not $DryRun -and (Get-Command ollama -ErrorAction SilentlyContinue)) {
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

foreach ($tag in ($ollamaPulls | Select-Object -Unique)) {
    $plannedOllama.Add($tag)
    $normT = if ($tag -like "*:*") { $tag } else { "${tag}:latest" }
    $alreadyInstalled = (-not $DryRun) -and (($installedOllamaTags -contains $tag) -or ($installedOllamaTags -contains $normT))
    if (-not $alreadyInstalled) {
        $plannedOllamaToPull.Add($tag)
        $script:TotalDownloadGb += (Get-OllamaTagSizeGb $tag)
        if ($DryRun -and -not $Json) {
            Write-Host "[DRY-RUN] ollama pull $tag ($(Get-OllamaTagSizeGb $tag) GB)" -ForegroundColor DarkCyan
        }
    }
}

# 2. Voice: Piper ONNX models for selected languages
$piperDir = Join-Path $paths.DockerDir "tts-router\models"
if ($Modules -contains "voice") {
    foreach ($voiceEntry in $catalog.piper_voices) {
        if ($VoiceLanguages -notcontains $voiceEntry.lang) { continue }
        $onnxObj = if ($voiceEntry.PSObject.Properties["onnx"] -and $voiceEntry.onnx) { $voiceEntry.onnx } else { $null }
        $jsonObj = if ($voiceEntry.PSObject.Properties["json"] -and $voiceEntry.json) { $voiceEntry.json } else { $null }
        $onnxUrl = if ($onnxObj) { [string]$onnxObj.url } elseif ($voiceEntry.PSObject.Properties["onnx_url"]) { [string]$voiceEntry.onnx_url } else { "" }
        if ($voiceEntry.source -eq "manual_or_community" -or [string]::IsNullOrWhiteSpace($onnxUrl)) {
            if (-not $Json) { Write-Host "[NOTE] Optional voice $($voiceEntry.id) has no direct upstream URL; skipping (fallback active)." -ForegroundColor DarkGray }
            continue
        }
        $sz = if ($voiceEntry.size_gb) { [double]$voiceEntry.size_gb } else { 0.08 }
        $onnxSize = if ($onnxObj -and $onnxObj.size_bytes) { [long]$onnxObj.size_bytes } else { 0 }
        $onnxSha = if ($onnxObj -and $onnxObj.sha256) { [string]$onnxObj.sha256 } else { "" }
        Add-PlannedDownload -Url $onnxUrl -DestPath (Join-Path $piperDir $voiceEntry.file) -SizeGb $sz -ExpectedMinBytes 1000000 -ExpectedSizeBytes $onnxSize -ExpectedSha256 $onnxSha
        $jsonUrl = if ($jsonObj) { [string]$jsonObj.url } elseif ($voiceEntry.PSObject.Properties["json_url"]) { [string]$voiceEntry.json_url } else { "" }
        if ($jsonUrl) {
            $jsonSize = if ($jsonObj -and $jsonObj.size_bytes) { [long]$jsonObj.size_bytes } else { 0 }
            $jsonSha = if ($jsonObj -and $jsonObj.sha256) { [string]$jsonObj.sha256 } else { "" }
            Add-PlannedDownload -Url $jsonUrl -DestPath (Join-Path $piperDir "$($voiceEntry.file).json") -SizeGb 0.0 -ExpectedMinBytes 100 -ExpectedSizeBytes $jsonSize -ExpectedSha256 $jsonSha
        }
        if ($voiceEntry.PSObject.Properties["builtin_in_router"] -and (-not [bool]$voiceEntry.builtin_in_router)) {
            $extraVoicesEntries[[string]$voiceEntry.id] = [ordered]@{
                file = [string]$voiceEntry.file
                lang = [string]$voiceEntry.lang
                name = if ($voiceEntry.PSObject.Properties["display_name"] -and $voiceEntry.display_name) { [string]$voiceEntry.display_name } else { "$($voiceEntry.lang.ToUpper()) - $($voiceEntry.id)" }
            }
        }
    }
}

# 3. Heavy LLM: llama-server Windows CUDA binary + cudart + Qwen4-35B-A3B GGUF
$componentsFile = Join-Path $RootDir "state\components.json"
$installedComponents = @{}
if (Test-Path -LiteralPath $componentsFile) {
    try {
        $prevComp = Get-Content -LiteralPath $componentsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $prevComp.PSObject.Properties) {
            if ($p.Name -notin @("schema_version", "updated_at")) {
                $installedComponents[$p.Name] = [string]$p.Value
            }
        }
    } catch {}
}

$llamaDir = $paths.LlamaDir
$llamaExe = Join-Path $llamaDir "llama-server.exe"
$binZip = Join-Path $llamaDir "llama-server-cuda.zip"
$rtZip = Join-Path $llamaDir "cudart-cuda.zip"
$needsLlamaExtract = $false
$llamaPin = if ($catalog.heavy_llm -and $catalog.heavy_llm.llama_cpp_release) { [string]$catalog.heavy_llm.llama_cpp_release } else { "" }
$llamaPinChanged = ($llamaPin -and $installedComponents.ContainsKey("llama_cpp") -and $installedComponents["llama_cpp"] -ne $llamaPin)
if ($Modules -contains "heavy-llm" -and $catalog.heavy_llm) {
    $cudaPkg = if ($CudaVersion -ge 13.5) { $catalog.heavy_llm.cuda_13_5 } else { $catalog.heavy_llm.cuda_12_4 }
    if ((-not (Test-Path -LiteralPath $llamaExe)) -or $llamaPinChanged) {
        $needsLlamaExtract = $true
        $binObj = if ($cudaPkg.PSObject.Properties["bin"] -and $cudaPkg.bin) { $cudaPkg.bin } else { $null }
        $rtObj = if ($cudaPkg.PSObject.Properties["cudart"] -and $cudaPkg.cudart) { $cudaPkg.cudart } else { $null }
        $binUrl = if ($binObj) { [string]$binObj.url } else { [string]$cudaPkg.bin_url }
        $rtUrl = if ($rtObj) { [string]$rtObj.url } else { [string]$cudaPkg.cudart_url }
        Add-PlannedDownload -Url $binUrl -DestPath $binZip -SizeGb ([double]$cudaPkg.size_gb) -ExpectedMinBytes 1000000 -ExpectedSizeBytes $(if ($binObj) { [long]$binObj.size_bytes } else { 0 }) -ExpectedSha256 $(if ($binObj) { [string]$binObj.sha256 } else { "" })
        Add-PlannedDownload -Url $rtUrl -DestPath $rtZip -SizeGb 0.1 -ExpectedMinBytes 1000000 -ExpectedSizeBytes $(if ($rtObj) { [long]$rtObj.size_bytes } else { 0 }) -ExpectedSha256 $(if ($rtObj) { [string]$rtObj.sha256 } else { "" })
    }
    foreach ($asset in $catalog.heavy_llm.qwen4_35b_a3b) {
        $dest = Join-Path $RootDir $asset.rel_path
        $aSize = if ($asset.PSObject.Properties["size_bytes"] -and $asset.size_bytes) { [long]$asset.size_bytes } else { 0 }
        $aSha = if ($asset.PSObject.Properties["sha256"] -and $asset.sha256) { [string]$asset.sha256 } else { "" }
        Add-PlannedDownload -Url $asset.url -DestPath $dest -SizeGb ([double]$asset.size_gb) -ExpectedMinBytes 1000000 -ExpectedSizeBytes $aSize -ExpectedSha256 $aSha
    }
}

# 4. Media: ComfyUI runtime + selected pipeline weights (deduplicated across pipelines)
$comfyDir = $paths.ComfyDir
$venvDoneMarker = Join-Path $comfyDir ".venv_deps_installed"
$needsComfyVenv = $false
if ($Modules -contains "media") {
    if ([string]::IsNullOrWhiteSpace($PytorchCudaIndex)) {
        throw "NVIDIA driver supports CUDA < 12.4 (pytorch_cuda_index is empty). Update your NVIDIA driver before installing ComfyUI."
    }
    $needsComfyVenv = -not (Test-Path -LiteralPath $venvDoneMarker)
    if ($needsComfyVenv) {
        $script:TotalDownloadGb += 7.0 # PyTorch + CUDA wheels + ComfyUI dependencies
    }
    if ($DryRun -and -not $Json) {
        Write-Host "[DRY-RUN] ComfyUI setup in $comfyDir (PyTorch=$PytorchCudaIndex, SageAttention=$UseSageAttention, Pipelines=$($ComfyPipelines -join ','))" -ForegroundColor DarkCyan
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
            $aSize = if ($asset.PSObject.Properties["size_bytes"] -and $asset.size_bytes) { [long]$asset.size_bytes } else { 0 }
            $aSha = if ($asset.PSObject.Properties["sha256"] -and $asset.sha256) { [string]$asset.sha256 } else { "" }
            Add-PlannedDownload -Url $asset.url -DestPath $dest -SizeGb ([double]$asset.size_gb) -ExpectedMinBytes $minBytes -ExpectedSizeBytes $aSize -ExpectedSha256 $aSha
        }
    }
}

# Disk preflight check against unified plan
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
$totalGb = [math]::Round($script:TotalDownloadGb, 2)
$sameDriveAsCSummary = ($rootDrive -ieq "C:")
$enoughDiskSummary = if ($sameDriveAsCSummary) {
    $cFreeGb -ge ($totalGb + $estCDockerGb + 5.0)
} else {
    ($rFreeGb -ge ($totalGb + 5.0)) -and ($cFreeGb -ge $estCDockerGb)
}

if (-not $DryRun -and -not $IgnoreDiskCheck -and -not $enoughDiskSummary) {
    if ($sameDriveAsCSummary) {
        throw "Insufficient disk space on C:. Installing onto C: requires ~$([math]::Round($totalGb + $estCDockerGb + 5.0, 1)) GB total free ($totalGb GB models + $estCDockerGb GB Docker + 5 GB headroom), have $cFreeGb GB. Free up space, choose another drive, or pass -IgnoreDiskCheck."
    }
    throw "Insufficient disk space. Need ~$([math]::Round($totalGb + 5.0, 1)) GB free on $rootDrive (have $rFreeGb GB) and ~$estCDockerGb GB free on C: (have $cFreeGb GB). Free up space, pick fewer modules/pipelines, or pass -IgnoreDiskCheck."
}

# === Execution phase ===
if (-not $DryRun) {
    if ($plannedOllamaToPull.Count -gt 0) {
        $ollamaUp = $false
        try {
            $r = Invoke-WebRequest -Uri "http://127.0.0.1:11434/api/version" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
            if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400) { $ollamaUp = $true }
        } catch {}
        if (-not $ollamaUp) {
            Write-Host "[INFO] Starting Ollama before pulling models..." -ForegroundColor Yellow
            if (-not (Start-OllamaHost -TimeoutSeconds 30)) {
                throw "Ollama did not start on 127.0.0.1:11434 within 30s."
            }
        }
        $recordedTags = New-Object System.Collections.Generic.List[string]
        $ollamaStateFile = Join-Path $RootDir "state\installed-ollama-models.json"
        if (Test-Path -LiteralPath $ollamaStateFile) {
            try {
                $prevOm = Get-Content -LiteralPath $ollamaStateFile -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($t in @($prevOm.tags)) { if ($t) { $recordedTags.Add([string]$t) } }
            } catch {}
        }
        foreach ($tag in $plannedOllamaToPull) {
            Write-Host "[PULL] ollama pull $tag" -ForegroundColor Yellow
            & ollama pull $tag
            if ($LASTEXITCODE -ne 0) { throw "ollama pull failed for $tag" }
            if ($recordedTags -notcontains $tag) { $recordedTags.Add([string]$tag) }
        }
        if ($recordedTags.Count -gt 0) {
            $omObj = [ordered]@{ schema_version = 1; updated_at = (Get-Date -Format "o"); tags = $recordedTags.ToArray() }
            Write-Utf8NoBomLf -Path $ollamaStateFile -Content (($omObj | ConvertTo-Json -Depth 4) + "`n")
        }
    }

    # Custom Modelfiles
    $ollamaStateFile = Join-Path $RootDir "state\installed-ollama-models.json"
    $customCreated = New-Object System.Collections.Generic.List[string]
    if ($Modules -contains "voice" -and $tierCfg.voice_modelfile) {
        $mfPath = Resolve-ModelfilePath ([string]$tierCfg.voice_modelfile)
        $voiceAlias = if ($Tier -eq "T1") { "gemma4-voice:e2b" } else { "gemma4-voice:e4b" }
        if ($mfPath) {
            & ollama create $voiceAlias -f $mfPath
            if ($LASTEXITCODE -ne 0) { throw "ollama create $voiceAlias failed" }
            $customCreated.Add($voiceAlias)
        }
    }
    if ($tierCfg.long_context_modelfile -and ($ollamaPulls -contains "qwen3.5:9b")) {
        $lcPath = Resolve-ModelfilePath ([string]$tierCfg.long_context_modelfile)
        if ($lcPath) {
            & ollama create qwen3.5:9b-64k -f $lcPath
            if ($LASTEXITCODE -ne 0) { throw "ollama create qwen3.5:9b-64k failed" }
            $customCreated.Add("qwen3.5:9b-64k")
        }
    }
    if ($customCreated.Count -gt 0) {
        $allTags = New-Object System.Collections.Generic.List[string]
        if (Test-Path -LiteralPath $ollamaStateFile) {
            try {
                $prevOm = Get-Content -LiteralPath $ollamaStateFile -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($t in @($prevOm.tags)) { if ($t -and ($allTags -notcontains [string]$t)) { $allTags.Add([string]$t) } }
            } catch {}
        }
        foreach ($ct in $customCreated) { if ($allTags -notcontains $ct) { $allTags.Add($ct) } }
        $omObj = [ordered]@{ schema_version = 1; updated_at = (Get-Date -Format "o"); tags = $allTags.ToArray() }
        Write-Utf8NoBomLf -Path $ollamaStateFile -Content (($omObj | ConvertTo-Json -Depth 4) + "`n")
    }

    # Download all deduplicated missing files with size & SHA-256 verification
    foreach ($dl in $plannedDownloads) {
        Invoke-ResumableDownload `
            -Url $dl.url `
            -DestPath $dl.dest `
            -ExpectedMinBytes ([long]$dl.min_bytes) `
            -ExpectedSizeBytes ([long]$dl.size_bytes) `
            -ExpectedSha256 ([string]$dl.sha256) `
            -Manifest $assetManifest `
            -ManifestPath $manifestFile `
            -ReplaceMismatchedFile:$ReplaceMismatched
    }

    # Register extra Piper voices in voices.json
    if ($extraVoicesEntries.Count -gt 0) {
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

    # Extract llama-server CUDA archives (staging + swap with rollback when updating an existing install)
    if ($needsLlamaExtract -and (Test-Path -LiteralPath $binZip) -and (Test-Path -LiteralPath $rtZip)) {
        if (Test-Path -LiteralPath $llamaExe) {
            $stagingDir = Join-Path $llamaDir ".staging-$llamaPin"
            if (Test-Path -LiteralPath $stagingDir) { Remove-Item -LiteralPath $stagingDir -Recurse -Force }
            New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
            Expand-Archive -LiteralPath $binZip -DestinationPath $stagingDir -Force
            Expand-Archive -LiteralPath $rtZip -DestinationPath $stagingDir -Force
            $swapRes = Update-PinnedLlamaServer `
                -LlamaDir $llamaDir `
                -StagingDir $stagingDir `
                -StopProcessFn {
                    $expectedLlamaExe = [System.IO.Path]::GetFullPath($llamaExe)
                    Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
                        if ($_.ExecutablePath -and ([System.IO.Path]::GetFullPath($_.ExecutablePath) -ieq $expectedLlamaExe)) {
                            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
                        }
                    }
                } `
                -HealthCheckFn {
                    $testExe = Join-Path $llamaDir "llama-server.exe"
                    if (-not (Test-Path -LiteralPath $testExe)) { return $false }
                    & $testExe --version *> $null
                    return ($LASTEXITCODE -eq 0)
                }
            Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
            if ($swapRes.RolledBack) {
                throw "Updated llama-server failed smoke check; rolled back to previous binary."
            }
        } else {
            Expand-Archive -LiteralPath $binZip -DestinationPath $llamaDir -Force
            Expand-Archive -LiteralPath $rtZip -DestinationPath $llamaDir -Force
        }
        Remove-Item -LiteralPath $binZip, $rtZip -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $llamaExe)) {
            throw "Expected llama-server.exe not found at $llamaExe after extracting $binZip."
        }
        if ($llamaPin) { $installedComponents["llama_cpp"] = $llamaPin }
    } elseif ($Modules -contains "heavy-llm" -and $llamaPin -and (Test-Path -LiteralPath $llamaExe)) {
        $installedComponents["llama_cpp"] = $llamaPin
    }

    # Setup/update ComfyUI runtime, custom nodes, venv, and SageAttention
    if ($Modules -contains "media") {
        $targetComfy = [string]$catalog.comfyui_runtime.comfyui_commit
        $targetGguf = [string]$catalog.comfyui_runtime.gguf_commit
        $targetMm = [string]$catalog.comfyui_runtime.mmaudio_commit
        $comfyUpdated = $false
        $ggufUpdated = $false
        $mmUpdated = $false
        if (-not (Test-Path -LiteralPath (Join-Path $comfyDir "main.py"))) {
            & git clone https://github.com/comfyanonymous/ComfyUI.git $comfyDir
            if ($LASTEXITCODE -ne 0) { throw "git clone ComfyUI failed into $comfyDir" }
            & git -C $comfyDir checkout $targetComfy
            if ($LASTEXITCODE -ne 0) { throw "git checkout ComfyUI commit failed" }
            $installedComponents["comfyui"] = $targetComfy
        } elseif ($installedComponents["comfyui"] -ne $targetComfy) {
            $syncC = Sync-PinnedGitRepo -RepoDir $comfyDir -TargetCommit $targetComfy
            if ($syncC.Updated) { $comfyUpdated = $true; $installedComponents["comfyui"] = $syncC.Head }
            elseif (-not $syncC.SkippedDirty -and $syncC.Head) { $installedComponents["comfyui"] = $syncC.Head }
        }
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
            & git -C $ggufDir checkout $targetGguf
            if ($LASTEXITCODE -ne 0) { throw "git checkout ComfyUI-GGUF commit failed" }
            $installedComponents["comfyui_gguf"] = $targetGguf
        } elseif ($installedComponents["comfyui_gguf"] -ne $targetGguf) {
            $syncG = Sync-PinnedGitRepo -RepoDir $ggufDir -TargetCommit $targetGguf
            if ($syncG.Updated) { $ggufUpdated = $true; $installedComponents["comfyui_gguf"] = $syncG.Head }
            elseif (-not $syncG.SkippedDirty -and $syncG.Head) { $installedComponents["comfyui_gguf"] = $syncG.Head }
        }
        if ($ComfyPipelines -contains "wan-video") {
            $mmDir = Join-Path $comfyDir "custom_nodes\ComfyUI-MMAudio"
            if (-not (Test-Path -LiteralPath (Join-Path $mmDir ".git"))) {
                if (Test-Path -LiteralPath $mmDir) { Remove-Item -LiteralPath $mmDir -Recurse -Force -ErrorAction SilentlyContinue }
                & git clone https://github.com/kijai/ComfyUI-MMAudio.git $mmDir
                if ($LASTEXITCODE -ne 0) { throw "git clone ComfyUI-MMAudio failed" }
                & git -C $mmDir checkout $targetMm
                if ($LASTEXITCODE -ne 0) { throw "git checkout ComfyUI-MMAudio commit failed" }
                $installedComponents["comfyui_mmaudio"] = $targetMm
            } elseif ($installedComponents["comfyui_mmaudio"] -ne $targetMm) {
                $syncM = Sync-PinnedGitRepo -RepoDir $mmDir -TargetCommit $targetMm
                if ($syncM.Updated) { $mmUpdated = $true; $installedComponents["comfyui_mmaudio"] = $syncM.Head }
                elseif (-not $syncM.SkippedDirty -and $syncM.Head) { $installedComponents["comfyui_mmaudio"] = $syncM.Head }
            }
        }
        $venvPy = Join-Path $comfyDir ".venv\Scripts\python.exe"
        if ($needsComfyVenv -or $comfyUpdated -or $ggufUpdated) {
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
                    Write-Host "[WARN] sageattention smoke test failed; disabling --use-sage-attention in .env and stack.config.json so ComfyUI uses PyTorch SDPA." -ForegroundColor Yellow
                    $storedBind = Get-StoredBackendBind -RootDir $RootDir
                    $safeComfyFlags = "--listen $storedBind --port 8188 --reserve-vram 0.4 --preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
                    if (Test-Path -LiteralPath $paths.EnvFile) {
                        $rawEnv = Get-Content -LiteralPath $paths.EnvFile -Raw -Encoding UTF8
                        if ($rawEnv -match '(?m)^COMFYUI_FLAGS=') {
                            $patchedEnv = $rawEnv -replace '\s*--use-sage-attention\b', ''
                        } else {
                            $sepNl = if ($rawEnv.EndsWith("`n")) { "" } else { "`n" }
                            $patchedEnv = "${rawEnv}${sepNl}COMFYUI_FLAGS=$safeComfyFlags`n"
                        }
                        Write-Utf8NoBomLf -Path $paths.EnvFile -Content $patchedEnv
                    }
                    if (Test-Path -LiteralPath $manifestPath) {
                        try {
                            $mObj = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                            $mObj.use_sage_attention = $false
                            if ($mObj.PSObject.Properties["comfyui_flags"] -and $mObj.comfyui_flags) {
                                $mObj.comfyui_flags = ([string]$mObj.comfyui_flags -replace '\s*--use-sage-attention\b', '').Trim()
                            } else {
                                $mObj | Add-Member -NotePropertyName "comfyui_flags" -NotePropertyValue $safeComfyFlags -Force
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
        if ($ComfyPipelines -contains "wan-video") {
            $mmMarker = Join-Path $comfyDir ".mmaudio_deps_installed"
            $mmReq = Join-Path $comfyDir "custom_nodes\ComfyUI-MMAudio\requirements.txt"
            if ((Test-Path -LiteralPath $mmReq) -and ((-not (Test-Path -LiteralPath $mmMarker)) -or $mmUpdated)) {
                & uv pip install --python $venvPy -r $mmReq
                if ($LASTEXITCODE -ne 0) { throw "uv pip install ComfyUI-MMAudio requirements failed" }
                Write-Utf8NoBomLf -Path $mmMarker -Content "ok`n"
            }
        }
    }

    if ($installedComponents.Count -gt 0) {
        $compOut = [ordered]@{ schema_version = 1; updated_at = (Get-Date -Format "o") }
        foreach ($ck in ($installedComponents.Keys | Sort-Object)) { $compOut[$ck] = $installedComponents[$ck] }
        Write-Utf8NoBomLf -Path $componentsFile -Content (($compOut | ConvertTo-Json -Depth 4) + "`n")
    }

    Set-InstallState -RootDir $RootDir -Stage "assets_installed" -Data @{
        tier      = $Tier
        modules   = $Modules
        pipelines = $ComfyPipelines
    }
} else {
    if ($DryRun -and $Modules -contains "voice") {
        if (-not $Json) {
            Write-Host "[DRY-RUN] Voice sidecar entries: $($extraVoicesEntries.Keys -join ', ')" -ForegroundColor DarkCyan
        }
    }
    if ($DryRun -and $Modules -contains "voice" -and $tierCfg.voice_modelfile) {
        $mfPath = Resolve-ModelfilePath ([string]$tierCfg.voice_modelfile)
        $voiceAlias = if ($Tier -eq "T1") { "gemma4-voice:e2b" } else { "gemma4-voice:e4b" }
        if ($mfPath -and -not $Json) { Write-Host "[DRY-RUN] ollama create $voiceAlias -f $mfPath" -ForegroundColor DarkCyan }
    }
    if ($DryRun -and $tierCfg.long_context_modelfile -and ($ollamaPulls -contains "qwen3.5:9b")) {
        $lcPath = Resolve-ModelfilePath ([string]$tierCfg.long_context_modelfile)
        if ($lcPath -and -not $Json) { Write-Host "[DRY-RUN] ollama create qwen3.5:9b-64k -f $lcPath" -ForegroundColor DarkCyan }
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
