<#
.SYNOPSIS
    Module-aware post-install verification and diagnostic doctor for local-ai-workstation.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-AI-Stack.ps1 -RootDir C:\AI
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-AI-Stack.ps1 -RootDir C:\AI -Diagnose
#>
[CmdletBinding()]
param(
    [string]$RootDir = "",
    [switch]$Diagnose,
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

$commonMod = Join-Path $PSScriptRoot "Common.psm1"
Import-Module $commonMod -Force
Update-SessionPath

$RootDir = Resolve-AiStackRoot -ScriptDir $PSScriptRoot -ExplicitRoot $RootDir
$paths = Resolve-AiStackPaths -RootDir $RootDir
$envMap = Read-DotEnvFile -EnvPath $paths.EnvFile
$modules = @(Get-AiStackModules -EnvMap $envMap)
$webUiPort = if ($envMap.ContainsKey("WEBUI_PORT") -and $envMap["WEBUI_PORT"]) { $envMap["WEBUI_PORT"] } else { "3000" }

$failures = New-Object System.Collections.Generic.List[string]
function Pass([string]$Msg) { Write-Host "[OK]   $Msg" -ForegroundColor Green }
function Fail([string]$Msg) { Write-Host "[FAIL] $Msg" -ForegroundColor Red; $failures.Add($Msg) }
function Note([string]$Msg) { Write-Host "[INFO] $Msg" -ForegroundColor Yellow }
function StrictCheck([string]$Msg) { if ($Strict) { Fail $Msg } else { Note $Msg } }

Write-Host "=== Local AI Stack Verification (Modules: $($modules -join ', ')) ===" -ForegroundColor Cyan

# 1. Expected containers
$expectedContainers = New-Object System.Collections.Generic.List[string]
$expectedContainers.Add("open-webui")
if ($modules -contains "rag") { $expectedContainers.Add("open-webui-docling") }
if ($modules -contains "search") { $expectedContainers.Add("open-webui-searxng") }
if ($modules -contains "voice") { $expectedContainers.Add("open-webui-speaches"); $expectedContainers.Add("open-webui-tts-router") }
if ($modules -contains "sandbox") { $expectedContainers.Add("open-webui-jupyter"); $expectedContainers.Add("open-webui-mcp-web"); $expectedContainers.Add("open-webui-mcp-workspace") }
if ($modules -contains "lan-https") { $expectedContainers.Add("open-webui-caddy") }

foreach ($cname in $expectedContainers) {
    $status = docker inspect -f "{{.State.Status}}" $cname 2>$null
    if ($LASTEXITCODE -eq 0 -and $status -eq "running") {
        Pass "Container running: $cname"
    } else {
        Fail "Container not running: $cname (status='$status')"
    }
}

# 2. Open WebUI health, host UI reachability, & Ollama bridge
docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=3)" *> $null
if ($LASTEXITCODE -eq 0) { Pass "Open WebUI /health OK" } else { Fail "Open WebUI /health failed" }

try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.Connect("127.0.0.1", [int]$webUiPort)
    $tcp.Close()
    Pass "Host UI port 127.0.0.1:$webUiPort reachable"
} catch {
    Fail "Host UI port 127.0.0.1:$webUiPort unreachable"
}

docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://host.docker.internal:11434/api/version', timeout=4)" *> $null
if ($LASTEXITCODE -eq 0) { Pass "Docker -> Ollama bridge (:11434) OK" } else { Fail "Docker -> Ollama bridge (:11434) failed" }

function Test-OllamaTagPresent {
    param(
        [string]$OllamaListOutput,
        [Parameter(Mandatory = $true)]
        [string]$ExpectedTag
    )
    if ([string]::IsNullOrWhiteSpace($OllamaListOutput)) { return $false }
    $normExp = $ExpectedTag.Trim().ToLowerInvariant()
    if ($normExp -notlike "*:*") { $normExp = "${normExp}:latest" }
    foreach ($line in ($OllamaListOutput -split "`r?`n")) {
        $trim = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trim) -or $trim -match '^NAME\s+') { continue }
        $col1 = (($trim -split '\s+')[0]).Trim().ToLowerInvariant()
        if ($col1 -notlike "*:*") { $col1 = "${col1}:latest" }
        if ($col1 -eq $normExp) { return $true }
    }
    return $false
}

$manifestPath = Join-Path $RootDir "stack.config.json"
if ((Test-Path -LiteralPath $manifestPath) -and (Get-Command ollama -ErrorAction SilentlyContinue)) {
    $olList = (& ollama list 2>$null) -join "`n"
    $cfg = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (($modules -contains "rag") -and $cfg.rag_embed_model) {
        if (Test-OllamaTagPresent -OllamaListOutput $olList -ExpectedTag ([string]$cfg.rag_embed_model)) {
            Pass "Ollama embedding model present: $($cfg.rag_embed_model)"
        } else {
            Fail "Ollama embedding model missing: $($cfg.rag_embed_model)"
        }
    }
    $expectedChats = @()
    if ($cfg.PSObject.Properties["chat_models"] -and $cfg.chat_models -and @($cfg.chat_models).Count -gt 0) {
        $expectedChats = @($cfg.chat_models)
    } else {
        $catPath = Join-Path $RootDir "skills\local-ai-workstation\references\model-catalog.json"
        if ((Test-Path -LiteralPath $catPath) -and $cfg.tier) {
            try {
                $cat = Get-Content -LiteralPath $catPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $tc = $cat.ollama.tiers.([string]$cfg.tier)
                if ($tc -and $tc.chat) { $expectedChats = @($tc.chat) }
            } catch {}
        }
    }
    foreach ($cm in $expectedChats) {
        if (Test-OllamaTagPresent -OllamaListOutput $olList -ExpectedTag ([string]$cm)) {
            Pass "Ollama chat model present: $cm"
        } else {
            Fail "Ollama chat model missing: $cm"
        }
    }
}

# Offline mode check on open-webui
$hfOff = docker exec open-webui printenv HF_HUB_OFFLINE 2>$null
if ($hfOff -eq "1") { Pass "Open WebUI offline mode active (HF_HUB_OFFLINE=1)" }
else { StrictCheck "Open WebUI HF_HUB_OFFLINE='$hfOff' (restart without -BootstrapOnline to lock offline mode)" }

# Admin account check (all installs)
@'
import sqlite3
c = sqlite3.connect('/app/backend/data/webui.db')
assert c.execute("SELECT COUNT(*) FROM user WHERE role='admin'").fetchone()[0] >= 1
'@ | docker exec -i open-webui python3 - *> $null
if ($LASTEXITCODE -eq 0) { Pass "Open WebUI admin account present" } else { StrictCheck "Open WebUI admin account not created yet (create admin account in browser then run sync_webui_config.py)" }

function Test-InternalContainerIsolation([string]$ContainerName) {
    $pyOk = docker exec $ContainerName python3 -c "print('PY_OK')" 2>$null
    if ($LASTEXITCODE -ne 0 -or ("$pyOk".Trim() -ne "PY_OK")) {
        Fail "${ContainerName}: cannot execute Python inside container (is it running?)"
        return
    }

    docker exec $ContainerName python3 -c "import socket; s=socket.create_connection(('1.1.1.1', 443), 2); s.close()" *> $null
    if ($LASTEXITCODE -ne 0) { Pass "${ContainerName}: outbound internet (1.1.1.1:443) blocked" }
    else { Fail "${ContainerName}: outbound internet FAILED (reached 1.1.1.1:443!)" }

    docker exec $ContainerName python3 -c "import socket; s=socket.create_connection(('host.docker.internal', 11434), 2); s.close()" *> $null
    if ($LASTEXITCODE -ne 0) { Pass "${ContainerName}: host.docker.internal:11434 blocked" }
    else { Fail "${ContainerName}: host.docker.internal:11434 FAILED (reachable from internal container!)" }
}

# 3. Module-specific checks
if ($modules -contains "rag") {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://docling:5001/health', timeout=4)" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "RAG Docling bridge (:5001) OK" } else { Fail "RAG Docling bridge (:5001) failed" }
    Test-InternalContainerIsolation "open-webui-docling"

    $lowRamTest = ($envMap.ContainsKey("LOW_RAM_MODE") -and $envMap["LOW_RAM_MODE"] -match '^(?i:1|true|yes)$')
    $rerankTest = if ($envMap.ContainsKey("RAG_RERANKING_MODEL")) { $envMap["RAG_RERANKING_MODEL"].Trim() } else { "BAAI/bge-reranker-v2-m3" }
    if ($lowRamTest -or [string]::IsNullOrWhiteSpace($rerankTest)) {
        Pass "RAG reranker skipped in low-RAM mode (RAG_RERANKING_MODEL empty)"
    } else {
        docker exec open-webui python3 -c "from pathlib import Path; assert any(Path('/app/backend/data/cache/embedding/models').glob('*bge-reranker-v2-m3*')) or any(Path('/app/backend/data/cache/huggingface/hub').glob('*bge-reranker-v2-m3*'))" *> $null
        if ($LASTEXITCODE -eq 0) { Pass "RAG reranker cache (bge-reranker-v2-m3) present" } else { StrictCheck "RAG reranker cache not detected yet (run Start-AI-Stack.ps1 -BootstrapOnline)" }
    }
}

if ($modules -contains "search") {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://searxng:8080/healthz', timeout=4)" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Search SearXNG bridge (:8080) OK" } else { Fail "Search SearXNG bridge (:8080) failed" }
}

if ($modules -contains "voice") {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://speaches:8000/health', timeout=4)" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Voice Speaches bridge (:8000) OK" } else { Fail "Voice Speaches bridge (:8000) failed" }

    docker exec open-webui-speaches python3 -c "from pathlib import Path; assert any(Path('/home/ubuntu/.cache/huggingface/hub').glob('*faster-whisper*'))" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Voice Speaches Whisper cache present" } else { StrictCheck "Speaches faster-whisper cache not detected yet (run Start-AI-Stack.ps1 -BootstrapOnline)" }

    docker exec open-webui python3 -c "import json, urllib.request; d=json.loads(urllib.request.urlopen('http://tts-router:8001/v1/audio/voices', timeout=4).read()); assert len(d.get('voices', [])) > 0" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Voice tts-router bridge (:8001) & voices catalog OK" } else { Fail "Voice tts-router bridge (:8001) or voices catalog failed" }
    Test-InternalContainerIsolation "open-webui-speaches"
    Test-InternalContainerIsolation "open-webui-tts-router"

    $vModelId = if ($envMap.ContainsKey("VOICE_MODEL_ID") -and $envMap["VOICE_MODEL_ID"]) { $envMap["VOICE_MODEL_ID"] } else { "" }
    if ($vModelId -match 'voice') {
        docker exec -e V_MODEL_ID="$vModelId" open-webui python3 -c "import os, sqlite3; c=sqlite3.connect('/app/backend/data/webui.db'); r=c.execute('SELECT id FROM model WHERE id=?', (os.environ['V_MODEL_ID'],)).fetchone(); assert r is not None" *> $null
        if ($LASTEXITCODE -eq 0) { Pass "Open WebUI voice preset synced: $vModelId" } else { StrictCheck "Open WebUI voice preset '$vModelId' not synced yet (run sync_webui_config.py)" }
    }
}

if ($modules -contains "lan-https") {
    $caFile = Join-Path $paths.DockerDir "caddy-root-ca.crt"
    if (Test-Path -LiteralPath $caFile) { Pass "Caddy Root CA exported: $caFile" } else { StrictCheck "caddy-root-ca.crt not exported yet (run Start-AI-Stack.ps1 -BootstrapOnline)" }
    $caTrusted = @(Get-ChildItem -Path Cert:\LocalMachine\Root, Cert:\CurrentUser\Root -ErrorAction SilentlyContinue | Where-Object { $_.Subject -like '*Caddy Local Authority*' })
    if ($caTrusted.Count -gt 0) { Pass "Caddy Local Authority trusted in Windows Root store" } else { StrictCheck "Caddy Local Authority not yet trusted in Windows Root store" }
}

if ($modules -contains "sandbox") {
    Test-InternalContainerIsolation "open-webui-jupyter"
    Test-InternalContainerIsolation "open-webui-mcp-workspace"

    docker exec open-webui python3 -c "import socket; s=socket.create_connection(('mcp-web', 8002), 3); s.close()" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "MCP web bridge (:8002) OK" } else { Fail "MCP web bridge (:8002) failed" }

    docker exec open-webui python3 -c "import socket; s=socket.create_connection(('mcp-workspace', 8002), 3); s.close()" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "MCP workspace bridge (:8002) OK" } else { Fail "MCP workspace bridge (:8002) failed" }
}

if ($modules -contains "heavy-llm") {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://host.docker.internal:8085/health', timeout=4)" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Docker -> llama-server bridge (:8085) OK" } else { Fail "Docker -> llama-server bridge (:8085) failed" }

    $llamaKey = if ($envMap.ContainsKey("LLAMA_SERVER_API_KEY")) { $envMap["LLAMA_SERVER_API_KEY"] } else { "" }
    if ($llamaKey) {
        try {
            $lmResp = Invoke-RestMethod -Uri "http://127.0.0.1:8085/models" -Headers @{ Authorization = "Bearer $llamaKey" } -TimeoutSec 4 -ErrorAction Stop
            if ($lmResp.data -and @($lmResp.data).Count -gt 0) { Pass "llama-server /models authenticated OK ($(@($lmResp.data).Count) preset(s))" }
            else { Fail "llama-server /models returned 0 presets (check presets.ini and GGUF path)" }
        } catch {
            Fail "llama-server authenticated /models check failed: $($_.Exception.Message)"
        }
    }
}

if (($modules -contains "heavy-llm") -or ($modules -contains "media")) {
    @'
import sqlite3
c = sqlite3.connect('/app/backend/data/webui.db')
f = c.execute("SELECT is_active FROM function WHERE id='vram_arbitrator'").fetchone()
assert f and f[0] == 1
'@ | docker exec -i open-webui python3 - *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Open WebUI active vram_arbitrator filter verified" } else { StrictCheck "vram_arbitrator filter not yet synced (create admin account then run sync_webui_config.py)" }
}

if ($modules -contains "media") {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://host.docker.internal:8188/vram_guard/status', timeout=4)" *> $null
    if ($LASTEXITCODE -eq 0) { Pass "Docker -> ComfyUI vram_guard bridge (:8188) OK" } else { Fail "Docker -> ComfyUI vram_guard bridge (:8188) failed" }

    if (Test-Path -LiteralPath $manifestPath) {
        $catPath = Join-Path $RootDir "skills\local-ai-workstation\references\model-catalog.json"
        if (Test-Path -LiteralPath $catPath) {
            try {
                $cfgM = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $catM = Get-Content -LiteralPath $catPath -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($pipeId in @($cfgM.comfyui_pipelines)) {
                    $pc = $catM.comfyui_pipelines.$pipeId
                    if ($pc -and $pc.assets) {
                        $missingAssets = @($pc.assets | Where-Object { -not (Test-Path -LiteralPath (Join-Path (Join-Path $paths.ComfyDir "models") $_.rel_path)) })
                        if ($missingAssets.Count -eq 0) { Pass "ComfyUI pipeline weights present: $pipeId" }
                        else { Fail "ComfyUI pipeline '$pipeId' missing $($missingAssets.Count) weight file(s) under $($paths.ComfyDir)\models" }
                    }
                }
            } catch {}
        }
    }
}

# 4. Firewall rules verification (enabled block rules must exist for all 3 backend ports: 11434, 8188, 8085)
if (Test-BackendFirewallRules) {
    Pass "Windows Firewall block rules verified for ports 11434, 8188, and 8085"
} else {
    StrictCheck "Missing enabled 'AI-Stack:*' Windows Firewall block rules for one or more backend ports (11434, 8188, 8085); run scripts/harden_firewall.ps1 as Administrator."
}

# 5. Optional diagnostic checks
if ($Diagnose) {
    Write-Host "`n--- Diagnostics ---" -ForegroundColor Cyan
    $wp = Get-Process -Name "wallpaper64", "webwallpaper64" -ErrorAction SilentlyContinue
    if ($wp) { Note "Wallpaper Engine is running (~250-400 MiB VRAM). Pause it if LLMs spill to CPU." }
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        $vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
        Note "GPU VRAM (used / free / total): $vram"
    }
    if ($modules -contains "lan-https") {
        $pubProfiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' })
        if ($pubProfiles.Count -gt 0) {
            Note "Active network profile is 'Public' ($($pubProfiles.Name -join ', ')). Switch to 'Private' so LAN devices can reach port $webUiPort."
        }
    }
}

Write-Host ""
if ($failures.Count -gt 0) {
    Write-Host "VERIFICATION FAILED ($($failures.Count) issue(s))." -ForegroundColor Red
    exit 1
}
if (Test-Path -LiteralPath (Join-Path $RootDir "stack.config.json")) {
    Set-InstallState -RootDir $RootDir -Stage "verified" -Data @{ modules = $modules }
}
Write-Host "VERIFICATION PASSED." -ForegroundColor Green
exit 0
