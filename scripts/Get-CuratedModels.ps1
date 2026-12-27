<#
.SYNOPSIS
    Filters model-catalog.json to curated Ollama models, embeddings, voice languages,
    and ComfyUI pipelines that fit the user's GPU VRAM, system RAM, and required capabilities.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-CuratedModels.ps1 -Tier T2 -VramGb 8 -RamGb 16 -Json
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-CuratedModels.ps1 -Tier T3 -VramGb 12 -RamGb 32 -RequireTools -Json
#>
[CmdletBinding()]
param(
    [string]$RootDir = "",

    [string]$CatalogPath = "",

    [string]$ProbeJson = "",

    [ValidateSet("T0", "T1", "T2", "T3", "T4", "T5")]
    [string]$Tier = "T3",

    [double]$VramGb = -1,

    [int]$RamGb = -1,

    [string[]]$Roles = @(),

    [switch]$RequireTools,

    [switch]$RequireVision,

    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force

$RootDir = Resolve-AiStackRoot -ScriptDir $PSScriptRoot -ExplicitRoot $RootDir
if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
    $CatalogPath = Join-Path $RootDir "skills\local-ai-workstation\references\model-catalog.json"
}
if (-not (Test-Path -LiteralPath $CatalogPath)) {
    throw "model-catalog.json not found at $CatalogPath"
}
$catalog = Get-Content -LiteralPath $CatalogPath -Raw -Encoding UTF8 | ConvertFrom-Json

# Auto-load probe.json when provided or present in RootDir (uses nominal VRAM, never effective_vram_mib)
$computeCap = 0.0
$probePath = if (-not [string]::IsNullOrWhiteSpace($ProbeJson)) { $ProbeJson } else { Join-Path $RootDir "probe.json" }
if (Test-Path -LiteralPath $probePath) {
    try {
        $probe = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $PSBoundParameters.ContainsKey("Tier") -and $probe.recommendation -and $probe.recommendation.tier) {
            $Tier = [string]$probe.recommendation.tier
        }
        if (-not $PSBoundParameters.ContainsKey("VramGb") -and $probe.gpu -and $probe.gpu.nvidia -and $probe.gpu.nvidia.present) {
            $VramGb = [math]::Round([double]$probe.gpu.nvidia.vram_total_mib / 1024.0)
        }
        if ($probe.gpu -and $probe.gpu.nvidia -and $probe.gpu.nvidia.PSObject.Properties["compute_cap"] -and $probe.gpu.nvidia.compute_cap) {
            $computeCap = [double]$probe.gpu.nvidia.compute_cap
        }
        if (-not $PSBoundParameters.ContainsKey("RamGb") -and $probe.ram -and $probe.ram.total_gib) {
            $RamGb = [int]$probe.ram.total_gib
        }
    } catch {}
}

# Infer safe defaults from Tier when explicit VramGb/RamGb are omitted
if ($VramGb -lt 0) {
    $VramGb = switch ($Tier) {
        "T0" { 0 }
        "T1" { 6 }
        "T2" { 8 }
        "T3" { 12 }
        "T4" { 16 }
        "T5" { 24 }
        default { 12 }
    }
}
if ($RamGb -lt 0) {
    $RamGb = switch ($Tier) {
        "T0" { 16 }
        "T1" { 16 }
        "T2" { 16 }
        "T3" { 32 }
        "T4" { 32 }
        "T5" { 32 }
        default { 16 }
    }
}

$roleFilter = @(Split-CsvParam -Values $Roles)
$tierCfg = $catalog.ollama.tiers.$Tier
# +0.5 GB tolerance avoids filtering out 12 GB / 8 GB models when drivers report 12282 MiB (11.99 GB) or 8188 MiB (7.99 GB).
$vramBound = $VramGb + 0.5

$ramBound = $RamGb + 2 # +2 GB tolerance avoids downgrading 16/32 GB PCs with iGPU-reserved RAM
$eligibleModels = New-Object System.Collections.Generic.List[object]
foreach ($m in $catalog.ollama.models) {
    if ([double]$m.min_vram_gb -gt $vramBound) { continue }
    if ([int]$m.min_ram_gb -gt $ramBound) { continue }
    $caps = @($m.capabilities)
    if ($RequireTools -and ($caps -notcontains "tools")) { continue }
    if ($RequireVision -and ($caps -notcontains "vision")) { continue }
    if ($roleFilter.Count -gt 0) {
        $mRoles = @($m.roles)
        $matched = $false
        foreach ($rf in $roleFilter) { if ($mRoles -contains $rf) { $matched = $true; break } }
        if (-not $matched) { continue }
    }
    $eligibleModels.Add($m)
}

$byRole = [ordered]@{}
foreach ($r in @("general", "coding", "reasoning", "fast", "vision", "writing", "long_context", "voice")) {
    $matches = @($eligibleModels | Where-Object { @($_.roles) -contains $r } | Sort-Object { [double]$_.size_gb } -Descending)
    if ($matches.Count -gt 0) {
        $byRole[$r] = @($matches | ForEach-Object {
            [ordered]@{
                tag          = $_.tag
                name         = $_.name
                size_gb      = $_.size_gb
                capabilities = @($_.capabilities)
                license      = $_.license
                why          = $_.why
            }
        })
    }
}

$eligibleEmbeds = @(
    $catalog.ollama.embeddings | Where-Object { [double]$_.min_vram_gb -le $vramBound } | ForEach-Object {
        [ordered]@{
            tag       = $_.tag
            name      = $_.name
            size_gb   = $_.size_gb
            languages = $_.languages
            max_ctx   = $_.max_ctx
            why       = $_.why
        }
    }
)

$isTuringOrOlder = ($computeCap -gt 0.0 -and $computeCap -lt 8.0)
$eligiblePipelines = New-Object System.Collections.Generic.List[object]
foreach ($prop in $catalog.comfyui_pipelines.PSObject.Properties) {
    $pc = $prop.Value
    if ($isTuringOrOlder -and $prop.Name -eq "z-image") { continue }
    if ([double]$pc.min_vram_gb -le $vramBound -and [int]$pc.min_ram_gb -le $ramBound) {
        $pipeSize = 0.0
        foreach ($a in $pc.assets) { $pipeSize += [double]$a.size_gb }
        $eligiblePipelines.Add([ordered]@{
            id       = $prop.Name
            size_gb  = [math]::Round($pipeSize, 2)
            best_for = $pc.best_for
        })
    }
}

$voiceLangs = @(
    $catalog.piper_voices |
        Where-Object { $_.source -ne "manual_or_community" } |
        Select-Object -ExpandProperty lang -Unique
)

$heavyEligible = (
    $catalog.heavy_llm -and
    $vramBound -ge [double]$catalog.heavy_llm.min_vram_gb -and
    $ramBound -ge [int]$catalog.heavy_llm.min_ram_gb
)

$result = [ordered]@{
    tier                 = $Tier
    vram_gb              = $VramGb
    ram_gb               = $RamGb
    require_tools        = [bool]$RequireTools
    require_vision       = [bool]$RequireVision
    recommended_defaults = [ordered]@{
        chat       = @($tierCfg.chat)
        embed      = [string]$tierCfg.embed
        role_picks = $tierCfg.role_picks
    }
    eligible_count       = $eligibleModels.Count
    by_role              = $byRole
    embeddings           = $eligibleEmbeds
    voice_languages      = $voiceLangs
    comfyui_pipelines    = $eligiblePipelines.ToArray()
    heavy_llm_eligible   = [bool]$heavyEligible
}

if ($Json) {
    $result | ConvertTo-Json -Depth 7
} else {
    Write-Host "=== Curated Models for Tier $Tier (${VramGb} GB VRAM, ${RamGb} GB RAM) ===" -ForegroundColor Cyan
    Write-Host "Recommended default chat: $(($tierCfg.chat) -join ', ') | embed: $($tierCfg.embed)" -ForegroundColor Green
    foreach ($rk in $byRole.Keys) {
        $tags = ($byRole[$rk] | ForEach-Object { "$($_.tag) ($($_.size_gb) GB)" }) -join ", "
        Write-Host ("  {0,-13}: {1}" -f $rk, $tags)
    }
    Write-Host "Voice languages: $($voiceLangs -join ', ')" -ForegroundColor DarkCyan
    Write-Host "Heavy LLM (llama-server): $heavyEligible" -ForegroundColor DarkCyan
}
