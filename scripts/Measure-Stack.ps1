<#
.SYNOPSIS
    Reproducible benchmark runner for local-ai-workstation (chat, VRAM, voice, image).
    Runs 1 cold run plus at least 5 warm runs and writes structured JSON to benchmarks/results/.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Measure-Stack.ps1 -WarmRuns 5
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Measure-Stack.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$RootDir = "",

    [string]$OutputDir = "",

    [ValidateRange(5, 50)]
    [int]$WarmRuns = 5,

    [string[]]$Workloads = @("chat", "vram", "voice", "image"),

    [string]$ChatModel = "gemma4:12b",

    [int]$ContextLength = 16384,

    [string]$Prompt = "Explain in three concise sentences how KV cache quantization saves GPU VRAM.",

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force

$RootDir = Resolve-AiStackRoot -ScriptDir $PSScriptRoot -ExplicitRoot $RootDir
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $RootDir "benchmarks\results"
}

function Get-BenchmarkSummary {
    param(
        [Parameter(Mandatory = $true)]
        [double[]]$Values
    )
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    if ($n -eq 0) {
        return [ordered]@{ count = 0; min = 0.0; median = 0.0; max = 0.0 }
    }
    $mid = [int][math]::Floor($n / 2)
    $median = if (($n % 2) -eq 1) {
        [double]$sorted[$mid]
    } else {
        ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
    }
    return [ordered]@{
        count  = $n
        min    = [math]::Round([double]$sorted[0], 3)
        median = [math]::Round($median, 3)
        max    = [math]::Round([double]$sorted[$n - 1], 3)
    }
}

function Get-HardwareAndSoftwareMetadata {
    $gpu = [ordered]@{ name = ""; vram_total_mib = 0; driver_version = ""; cuda_version = "" }
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        $csv = (& nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
        if ($csv -and ($csv -split ',').Count -ge 3) {
            $p = $csv -split ','
            $gpu.name = $p[0].Trim()
            $gpu.vram_total_mib = [int]$p[1].Trim()
            $gpu.driver_version = $p[2].Trim()
        }
        $hdr = (& nvidia-smi 2>&1) -join "`n"
        if ($hdr -match 'CUDA(?:\s+UMD)?\s+Version:\s*(\d+\.\d+)') {
            $gpu.cuda_version = $Matches[1]
        }
    }
    $cpuName = try { (Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name.Trim() } catch { "" }
    $ramGiB = try { [int][math]::Round((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory / 1GB) } catch { 0 }
    $ollamaVer = if (Get-Command ollama -ErrorAction SilentlyContinue) { ((& ollama --version 2>&1 | Select-Object -First 1) -as [string]).Trim() } else { "" }
    $dockerVer = if (Get-Command docker -ErrorAction SilentlyContinue) { ((& docker --version 2>&1 | Select-Object -First 1) -as [string]).Trim() } else { "" }
    return [ordered]@{
        hardware = [ordered]@{
            gpu     = $gpu
            cpu     = $cpuName
            ram_gib = $ramGiB
        }
        software = [ordered]@{
            os         = "Windows 11"
            ps_version = $PSVersionTable.PSVersion.ToString()
            ollama     = $ollamaVer
            docker     = $dockerVer
        }
    }
}

function Get-VramUsedMiB {
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        $val = (& nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
        if ($val) { return [double]$val.Trim() }
    }
    return 0.0
}

$selected = @(Split-CsvParam -Values $Workloads)
$meta = Get-HardwareAndSoftwareMetadata
$report = [ordered]@{
    schema_version = 1
    recorded_at    = (Get-Date).ToUniversalTime().ToString("o")
    hardware       = $meta.hardware
    software       = $meta.software
    parameters     = [ordered]@{
        workloads      = $selected
        chat_model     = $ChatModel
        context_length = $ContextLength
        prompt         = $Prompt
        cold_runs      = 1
        warm_runs      = $WarmRuns
    }
    results        = [ordered]@{}
}

if ($DryRun) {
    Write-Host "[DRY-RUN] Would run workloads ($($selected -join ', ')) with 1 cold + $WarmRuns warm runs and write JSON to $OutputDir" -ForegroundColor DarkCyan
    $report | ConvertTo-Json -Depth 6
    exit 0
}

if ($selected -contains "vram") {
    $report.results["vram_idle_mib"] = Get-VramUsedMiB
}

if ($selected -contains "chat") {
    $body = @{
        model   = $ChatModel
        prompt  = $Prompt
        stream  = $false
        options = @{ num_ctx = $ContextLength }
    } | ConvertTo-Json -Depth 4
    $coldResp = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/generate" -Method Post -ContentType "application/json" -Body $body -TimeoutSec 180
    $coldTokPerSec = if ($coldResp.eval_duration -gt 0) { [math]::Round(($coldResp.eval_count / ($coldResp.eval_duration / 1e9)), 2) } else { 0.0 }
    $warmVals = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $WarmRuns; $i++) {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/generate" -Method Post -ContentType "application/json" -Body $body -TimeoutSec 180
        $tps = if ($r.eval_duration -gt 0) { [math]::Round(($r.eval_count / ($r.eval_duration / 1e9)), 2) } else { 0.0 }
        $warmVals.Add($tps)
    }
    $report.results["chat"] = [ordered]@{
        unit         = "tok/s"
        cold_run     = $coldTokPerSec
        warm_runs    = $warmVals.ToArray()
        warm_summary = (Get-BenchmarkSummary -Values $warmVals.ToArray())
        vram_used_mib = Get-VramUsedMiB
    }
}

if ($selected -contains "voice") {
    $ttsPayload = @{ input = "This is a local voice latency benchmark sentence."; voice = "auto"; response_format = "mp3" } | ConvertTo-Json
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-WebRequest -Uri "http://127.0.0.1:8001/v1/audio/speech" -Method Post -ContentType "application/json" -Body $ttsPayload -UseBasicParsing -TimeoutSec 60 | Out-Null
    $sw.Stop()
    $coldMs = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
    $warmMs = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $WarmRuns; $i++) {
        $sw.Restart()
        Invoke-WebRequest -Uri "http://127.0.0.1:8001/v1/audio/speech" -Method Post -ContentType "application/json" -Body $ttsPayload -UseBasicParsing -TimeoutSec 60 | Out-Null
        $sw.Stop()
        $warmMs.Add([math]::Round($sw.Elapsed.TotalMilliseconds, 1))
    }
    $report.results["voice_tts"] = [ordered]@{
        unit         = "ms"
        cold_run     = $coldMs
        warm_runs    = $warmMs.ToArray()
        warm_summary = (Get-BenchmarkSummary -Values $warmMs.ToArray())
    }
}

if ($selected -contains "image") {
    $wfPath = Join-Path $RootDir "comfyui\workflows\openwebui_z_image_turbo_api.json"
    if (Test-Path -LiteralPath $wfPath) {
        $wfJson = Get-Content -LiteralPath $wfPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $imgRuns = New-Object System.Collections.Generic.List[double]
        for ($i = 0; $i -le $WarmRuns; $i++) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $enq = Invoke-RestMethod -Uri "http://127.0.0.1:8188/prompt" -Method Post -ContentType "application/json" -Body (@{ prompt = $wfJson } | ConvertTo-Json -Depth 10) -TimeoutSec 30
            $pidStr = [string]$enq.prompt_id
            while ($true) {
                Start-Sleep -Milliseconds 500
                $hist = Invoke-RestMethod -Uri "http://127.0.0.1:8188/history/$pidStr" -TimeoutSec 10
                if ($hist.PSObject.Properties[$pidStr]) { break }
            }
            $sw.Stop()
            $imgRuns.Add([math]::Round($sw.Elapsed.TotalSeconds, 2))
        }
        $coldImg = $imgRuns[0]
        $warmImg = @($imgRuns | Select-Object -Skip 1)
        $report.results["image"] = [ordered]@{
            unit         = "seconds"
            workflow     = "openwebui_z_image_turbo_api.json"
            cold_run     = $coldImg
            warm_runs    = $warmImg
            warm_summary = (Get-BenchmarkSummary -Values $warmImg)
        }
    }
}

$stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss")
$outFile = Join-Path $OutputDir "benchmark-$stamp.json"
Write-Utf8NoBomLf -Path $outFile -Content (($report | ConvertTo-Json -Depth 8) + "`n")
Write-Host "[OK] Saved benchmark results to $outFile" -ForegroundColor Green
exit 0
