param(
    [switch]$NoBrowser,
    [switch]$Rebuild,
    [switch]$BootstrapOnline,
    [string]$RootDir = "",
    [string]$LanIp = ''
)

$ErrorActionPreference = 'Continue'
Write-Host "=== Starting local AI stack ===" -ForegroundColor Cyan

$commonMod = if (Test-Path (Join-Path $PSScriptRoot "Common.psm1")) {
    Join-Path $PSScriptRoot "Common.psm1"
} else {
    Join-Path $PSScriptRoot "scripts\Common.psm1"
}
Import-Module $commonMod -Force
Update-SessionPath

$RootDir = Resolve-AiStackRoot -ScriptDir $PSScriptRoot -ExplicitRoot $RootDir
$paths = Resolve-AiStackPaths -RootDir $RootDir
$dockerDir = $paths.DockerDir
$comfyDir = $paths.ComfyDir
$llamaLauncher = Join-Path $paths.LlamaDir "Start-LlamaServer.ps1"
$envFile = $paths.EnvFile

if (-not (Test-Path -LiteralPath $envFile)) {
    Write-Host "[ERROR] Missing $envFile. Copy .env.example and populate random hex tokens first." -ForegroundColor Red
    exit 1
}

try {
    $envMap = Read-DotEnvFile -EnvPath $envFile
    $secrets = Assert-RequiredSecrets -EnvMap $envMap -Keys @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY") -EnvPath $envFile
} catch {
    Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$modules = @(Get-AiStackModules -EnvMap $envMap)
$activeProfiles = @(Get-ComposeProfilesFromModules -Modules $modules)
$lanHttpsEnabled = ($modules -contains "lan-https")
$heavyLlmEnabled = ($modules -contains "heavy-llm")
$mediaEnabled = ($modules -contains "media")
$lowRamMode = ($envMap.ContainsKey("LOW_RAM_MODE") -and $envMap["LOW_RAM_MODE"] -match '^(?i:1|true|yes)$')
$webUiPort = if ($envMap.ContainsKey("WEBUI_PORT") -and -not [string]::IsNullOrWhiteSpace($envMap["WEBUI_PORT"])) { $envMap["WEBUI_PORT"] } else { "3000" }
if ([string]::IsNullOrWhiteSpace($LanIp)) {
    $LanIp = if ($envMap.ContainsKey("LAN_IP") -and -not [string]::IsNullOrWhiteSpace($envMap["LAN_IP"])) { $envMap["LAN_IP"] } else { '192.168.1.100' }
}
$composeFileArgs = @(Get-ComposeFileArgs -DockerDir $dockerDir -Modules $modules -LowRamMode $lowRamMode)
Write-Host "Active modules: $($modules -join ', ')" -ForegroundColor DarkCyan

function Test-HttpOk($url, $timeout = 2) {
    try {
        $r = Invoke-WebRequest -Uri $url -TimeoutSec $timeout -UseBasicParsing -ErrorAction Stop
        return ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400)
    } catch { return $false }
}

# 1. Warn if Wallpaper Engine is consuming VRAM.
$wp = Get-Process -Name "wallpaper64", "webwallpaper64" -ErrorAction SilentlyContinue
if ($wp) {
    Write-Host "[NOTE] Wallpaper Engine is running (~250-400 MiB VRAM). Pause it if you need maximum VRAM headroom." -ForegroundColor Yellow
}

# 2. Ensure Ollama host server is running and bound to 0.0.0.0:11434 (not loopback-only) so WSL2/Docker can reach it.
$ollamaRunning = Test-HttpOk "http://127.0.0.1:11434/api/version"
$ollamaLoopbackOnly = $false
if ($ollamaRunning) {
    $ollamaListeners = @(
        try {
            [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
                Where-Object { $_.Port -eq 11434 } |
                ForEach-Object { $_.Address.ToString() }
        } catch { @() }
    )
    if ($ollamaListeners.Count -gt 0 -and -not ($ollamaListeners | Where-Object { $_ -in @("0.0.0.0", "::") })) {
        $ollamaLoopbackOnly = $true
        Write-Host "[1/5] Ollama is bound to loopback only ($($ollamaListeners -join ', ')); restarting on 0.0.0.0:11434 for Docker/WSL2..." -ForegroundColor Yellow
        Get-Process -Name "ollama", "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }
}
if (-not $ollamaRunning -or $ollamaLoopbackOnly) {
    if (-not $ollamaLoopbackOnly) { Write-Host "[1/5] Starting Ollama server..." -ForegroundColor Yellow }
    $ollamaApp = "$env:LOCALAPPDATA\Programs\Ollama\ollama app.exe"
    $ollamaLaunchEnv = @{ OLLAMA_HOST = "0.0.0.0:11434" }
    foreach ($uk in @("OLLAMA_MODELS","OLLAMA_FLASH_ATTENTION","OLLAMA_KV_CACHE_TYPE","OLLAMA_GPU_OVERHEAD","OLLAMA_CONTEXT_LENGTH","OLLAMA_MAX_LOADED_MODELS","OLLAMA_NUM_PARALLEL","OLLAMA_KEEP_ALIVE","OLLAMA_NOHISTORY")) {
        $uv = [Environment]::GetEnvironmentVariable($uk, "User")
        if (-not [string]::IsNullOrWhiteSpace($uv)) { $ollamaLaunchEnv[$uk] = $uv }
    }
    Invoke-WithScopedEnv -SetEnv $ollamaLaunchEnv -RemoveEnv @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY", "LLAMA_API_KEY") -ScriptBlock {
        if (Test-Path $ollamaApp) {
            Start-Process -FilePath $ollamaApp -WindowStyle Minimized
        } else {
            Start-Process -FilePath "ollama" -ArgumentList "serve" -WindowStyle Hidden
        }
    }
    $ok = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 1
        if (Test-HttpOk "http://127.0.0.1:11434/api/version") { $ok = $true; break }
    }
    if ($ok) { Write-Host "      [OK] Ollama ready (0.0.0.0:11434)" -ForegroundColor Green }
    else     { Write-Host "      [WARN] Ollama is not responding yet on port 11434" -ForegroundColor Red }
} else {
    Write-Host "[1/5] Ollama is already running (0.0.0.0:11434)" -ForegroundColor Green
}

# 3. Ensure llama-server router mode is running (only when heavy-llm module is enabled).
if ($heavyLlmEnabled) {
    if (Test-Path $llamaLauncher) {
        if (-not (Test-HttpOk "http://127.0.0.1:8085/health")) {
            Write-Host "[2/5] Starting llama-server router (port 8085, 0 MiB idle VRAM)..." -ForegroundColor Yellow
            try {
                & $llamaLauncher -Silent -ApiKey $secrets["LLAMA_SERVER_API_KEY"]
            } catch {
                Write-Host "      [WARN] llama-server skipped: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        } else {
            Write-Host "[2/5] llama-server is already running (127.0.0.1:8085)" -ForegroundColor Green
        }
    }
} else {
    $staleLlama = Get-Process -Name "llama-server" -ErrorAction SilentlyContinue
    if ($staleLlama) {
        $staleLlama | Stop-Process -Force -ErrorAction SilentlyContinue
        Write-Host "[2/5] Stopped stale llama-server (heavy-llm module disabled)" -ForegroundColor DarkGray
    } else {
        Write-Host "[2/5] llama-server disabled (heavy-llm module not active)" -ForegroundColor DarkGray
    }
}

# 4. Start Docker Desktop and wait for the engine.
Write-Host "[3/5] Starting Docker Desktop (WSL2)..." -ForegroundColor Yellow
$dockerReady = $false
try {
    docker info *> $null
    if ($LASTEXITCODE -eq 0) { $dockerReady = $true }
} catch {}

if (-not $dockerReady) {
    docker desktop start *> $null
    if ($LASTEXITCODE -ne 0) {
        $dockerExe = Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe"
        if (Test-Path -LiteralPath $dockerExe) {
            Start-Process -FilePath $dockerExe
        }
    }
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 2
        docker info *> $null
        if ($LASTEXITCODE -eq 0) { $dockerReady = $true; break }
    }
}
if ($dockerReady) {
    $dockerOs = (docker info --format "{{.OSType}}" 2>$null | Select-Object -First 1)
    if ($dockerOs -and $dockerOs.Trim().ToLowerInvariant() -ne "linux") {
        Write-Host "      [ERROR] Docker Desktop is running in '$($dockerOs.Trim())' containers mode. Switch Docker Desktop to Linux containers (WSL2) and re-run." -ForegroundColor Red
        exit 1
    }
    Write-Host "      [OK] Docker engine ready (Linux/WSL2)" -ForegroundColor Green
} else {
    Write-Host "      [ERROR] Could not start Docker engine." -ForegroundColor Red
    exit 1
}

# 5. Start Docker Compose stack with secrets and explicit --profile flags scoped strictly to the compose invocation.
Write-Host "[4/5] Starting Docker stack ($dockerDir, profiles: $(if ($activeProfiles.Count -gt 0) { $activeProfiles -join ',' } else { 'core-only' }))..." -ForegroundColor Yellow
$profileArgs = New-Object System.Collections.Generic.List[string]
foreach ($prof in $activeProfiles) {
    $profileArgs.Add("--profile")
    $profileArgs.Add($prof)
}
$composeArgs = @("compose") + $composeFileArgs + $profileArgs.ToArray() + @("up", "-d", "--remove-orphans")
if ($Rebuild) { $composeArgs += "--build" }

$composeEnv = @{}
foreach ($k in $secrets.Keys) { $composeEnv[$k] = $secrets[$k] }
if ($BootstrapOnline) {
    $composeEnv["HF_HUB_OFFLINE"] = "0"
    $composeEnv["TRANSFORMERS_OFFLINE"] = "0"
    Write-Host "      [INFO] BootstrapOnline enabled: HF_HUB_OFFLINE=0, TRANSFORMERS_OFFLINE=0" -ForegroundColor DarkCyan
}

$composeExit = 1
Invoke-WithScopedEnv -SetEnv $composeEnv -RemoveEnv @("COMPOSE_PROFILES") -ScriptBlock {
    Push-Location $dockerDir
    & docker @composeArgs
    $script:composeExit = $LASTEXITCODE
    Pop-Location
}
if ($composeExit -ne 0) {
    Write-Host "      [ERROR] docker compose up failed (exit $composeExit). Aborting startup." -ForegroundColor Red
    exit $composeExit
}

# Reconcile deactivated profile containers so disabling a module stops/removes its stale container.
$profileContainerMap = @{
    "rag"       = @("open-webui-docling")
    "search"    = @("open-webui-searxng")
    "voice"     = @("open-webui-speaches", "open-webui-tts-router")
    "sandbox"   = @("open-webui-jupyter", "open-webui-mcp-tools")
    "lan-https" = @("open-webui-caddy")
}
$deactivatedRemoved = $false
foreach ($prof in $profileContainerMap.Keys) {
    if ($activeProfiles -notcontains $prof) {
        foreach ($cname in $profileContainerMap[$prof]) {
            $exists = docker ps -a --filter "name=^/${cname}$" --format "{{.Names}}" 2>$null
            if ($exists) {
                docker rm -f $cname *> $null
                $deactivatedRemoved = $true
                Write-Host "      [CLEANUP] Removed deactivated module container: $cname" -ForegroundColor DarkGray
            }
        }
    }
}

$bootstrapFailed = $false
$webuiMaxChecks = if ($BootstrapOnline) { 90 } else { 30 }
$webuiReady = $false
for ($i = 0; $i -lt $webuiMaxChecks; $i++) {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=2)" *> $null
    if ($LASTEXITCODE -eq 0) {
        $webuiReady = $true
        break
    }
    Start-Sleep -Seconds 2
}

if ($webuiReady) {
    if ($BootstrapOnline) {
        if ($modules -contains "voice") {
            Write-Host "      [BOOTSTRAP] Waiting for open-webui-speaches /health..." -ForegroundColor DarkCyan
            $spReady = $false
            for ($i = 0; $i -lt 30; $i++) {
                docker exec open-webui-speaches python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)" *> $null
                if ($LASTEXITCODE -eq 0) { $spReady = $true; break }
                Start-Sleep -Seconds 2
            }
            if ($spReady) {
                Write-Host "      [BOOTSTRAP] Downloading Speaches Whisper model..." -ForegroundColor DarkCyan
                $spOut = docker exec open-webui-speaches speaches-cli model download Systran/faster-whisper-base 2>&1
                if ($LASTEXITCODE -eq 0) { Write-Host "      [OK]   Cached Systran/faster-whisper-base" -ForegroundColor Green }
                else { $bootstrapFailed = $true; Write-Host "      [ERROR] Failed to cache faster-whisper-base (exit $LASTEXITCODE): $($spOut -join ' ')" -ForegroundColor Red }
                $vLangs = if ($envMap.ContainsKey("VOICE_LANGUAGES")) { $envMap["VOICE_LANGUAGES"] } else { "de,en,tr" }
                if ($vLangs -match '(?i)\ben\b') {
                    $koOut = docker exec open-webui-speaches speaches-cli model download speaches-ai/Kokoro-82M-v1.0-ONNX 2>&1
                    if ($LASTEXITCODE -eq 0) { Write-Host "      [OK]   Cached speaches-ai/Kokoro-82M-v1.0-ONNX" -ForegroundColor Green }
                    else { $bootstrapFailed = $true; Write-Host "      [ERROR] Failed to cache Kokoro-82M (exit $LASTEXITCODE): $($koOut -join ' ')" -ForegroundColor Red }
                }
            } else {
                $bootstrapFailed = $true
                Write-Host "      [ERROR] open-webui-speaches did not become healthy within 60s; STT/TTS model download skipped." -ForegroundColor Red
            }
        }
        if ($modules -contains "rag") {
            Write-Host "      [BOOTSTRAP] Pre-caching BAAI/bge-reranker-v2-m3 into /app/backend/data/cache/embedding/models..." -ForegroundColor DarkCyan
            $rrOut = docker exec -e HF_HUB_OFFLINE=0 -e TRANSFORMERS_OFFLINE=0 open-webui python3 -c "from huggingface_hub import snapshot_download; snapshot_download('BAAI/bge-reranker-v2-m3', cache_dir='/app/backend/data/cache/embedding/models')" 2>&1
            if ($LASTEXITCODE -eq 0) { Write-Host "      [OK]   Cached BAAI/bge-reranker-v2-m3" -ForegroundColor Green }
            else { $bootstrapFailed = $true; Write-Host "      [ERROR] Failed to cache BAAI/bge-reranker-v2-m3 (exit $LASTEXITCODE): $($rrOut -join ' ')" -ForegroundColor Red }
        }
        if ($lanHttpsEnabled) {
            $caddyRoot = Join-Path $dockerDir "caddy\data\caddy\pki\authorities\local\root.crt"
            $caExported = $false
            for ($i = 0; $i -lt 15; $i++) {
                if (Test-Path -LiteralPath $caddyRoot) {
                    Copy-Item -LiteralPath $caddyRoot -Destination (Join-Path $dockerDir "caddy-root-ca.crt") -Force
                    $caExported = $true
                    break
                }
                Start-Sleep -Seconds 2
            }
            if ($caExported) {
                Write-Host "      [OK]   Exported caddy-root-ca.crt (trust on Windows via: Import-Certificate -FilePath `"$dockerDir\caddy-root-ca.crt`" -CertStoreLocation Cert:\CurrentUser\Root)" -ForegroundColor Green
            } else {
                $bootstrapFailed = $true
                Write-Host "      [ERROR] Caddy local PKI root.crt did not appear within 30s; check 'docker logs open-webui-caddy'." -ForegroundColor Red
            }
        }
    }
    $syncOutput = docker exec open-webui python3 /app/sync_webui_config.py 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "      $($syncOutput -join ' ')" -ForegroundColor Green
        # On Day-2 config changes (non-BootstrapOnline), restart open-webui so in-memory app.state.config reloads SQLite
        $syncKeys = @("AI_STACK_MODULES","COMFYUI_PIPELINES","VOICE_LANGUAGES","VOICE_MODEL_ID","RAG_EMBEDDING_MODEL","ENABLE_HEAVY_LLM","ENABLE_IMAGE_GEN","ENABLE_IMAGE_EDIT","ENABLE_VIDEO_GEN","ENABLE_SEARCH","ENABLE_SANDBOX","WEBUI_PORT","LAN_IP")
        $sigStr = ($syncKeys | ForEach-Object { "$_=" + $(if ($envMap.ContainsKey($_)) { $envMap[$_] } else { "" }) }) -join "|"
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $curHash = ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sigStr))) -replace '-', '').ToLowerInvariant()
        $sha.Dispose()
        $hashFile = Join-Path $dockerDir ".last_sync_hash"
        $prevHash = if (Test-Path -LiteralPath $hashFile) { (Get-Content -LiteralPath $hashFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
        if ((-not $BootstrapOnline) -and (($prevHash -ne "" -and $prevHash -ne $curHash) -or $deactivatedRemoved)) {
            Write-Host "      [INFO] Modular config changed; restarting open-webui to reload synced SQLite config..." -ForegroundColor DarkCyan
            docker restart open-webui *> $null
            $restartedOk = $false
            for ($ri = 0; $ri -lt 30; $ri++) {
                Start-Sleep -Seconds 2
                docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=2)" *> $null
                if ($LASTEXITCODE -eq 0) { $restartedOk = $true; break }
            }
            if ($restartedOk) { Write-Host "      [OK]   open-webui healthy after restart" -ForegroundColor Green }
            else { Write-Host "      [WARN] open-webui did not pass /health within 60s after restart" -ForegroundColor Yellow }
        }
        Write-Utf8NoBomLf -Path $hashFile -Content "$curHash`n"
    } else {
        if ($BootstrapOnline) { $bootstrapFailed = $true }
        Write-Host "      [WARN] sync_webui_config.py failed (exit $LASTEXITCODE): $($syncOutput -join ' ')" -ForegroundColor Red
    }
} else {
    if ($BootstrapOnline) { $bootstrapFailed = $true }
    Write-Host "      [WARN] Open WebUI did not pass /health within $($webuiMaxChecks * 2)s; skipped sync_webui_config.py" -ForegroundColor Yellow
}

# 6. Start native ComfyUI (only when media module is enabled) with ONLY LLAMA_SERVER_API_KEY.
if ($mediaEnabled) {
    $shaKey = [System.Security.Cryptography.SHA256]::Create()
    $curLlamaKeyHash = ([BitConverter]::ToString($shaKey.ComputeHash([System.Text.Encoding]::UTF8.GetBytes([string]$secrets["LLAMA_SERVER_API_KEY"]))) -replace '-', '').ToLowerInvariant()
    $shaKey.Dispose()
    $llamaKeyHashFile = Join-Path $comfyDir ".last_llama_key_hash"
    $prevLlamaKeyHash = if (Test-Path -LiteralPath $llamaKeyHashFile) { (Get-Content -LiteralPath $llamaKeyHashFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
    $comfyRunning = Test-HttpOk "http://127.0.0.1:8188/system_stats"
    if ($comfyRunning -and $prevLlamaKeyHash -ne "" -and $prevLlamaKeyHash -ne $curLlamaKeyHash) {
        Write-Host "[5/5] LLAMA_SERVER_API_KEY rotated; restarting ComfyUI so ollama_vram_guard picks up the new key..." -ForegroundColor Yellow
        $comfyPidFileRot = Join-Path $comfyDir "comfyui.pid"
        if (Test-Path -LiteralPath $comfyPidFileRot) {
            $rawPidRot = "$(Get-Content -LiteralPath $comfyPidFileRot -Raw -ErrorAction SilentlyContinue)".Trim()
            $parsedPidRot = 0
            if ([int]::TryParse($rawPidRot, [ref]$parsedPidRot) -and $parsedPidRot -gt 0) {
                Stop-Process -Id $parsedPidRot -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
            }
        }
        $comfyRunning = Test-HttpOk "http://127.0.0.1:8188/system_stats"
    }
    if (-not $comfyRunning) {
        $comfyFlags = if ($envMap.ContainsKey("COMFYUI_FLAGS") -and -not [string]::IsNullOrWhiteSpace($envMap["COMFYUI_FLAGS"])) {
            $envMap["COMFYUI_FLAGS"]
        } else {
            "--listen 0.0.0.0 --port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
        }
        Write-Host "[5/5] Starting native ComfyUI (port 8188)..." -ForegroundColor Yellow
        $py = Join-Path $comfyDir ".venv\Scripts\python.exe"
        $comfyMain = Join-Path $comfyDir "main.py"
        if ((Test-Path $py) -and (Test-Path $comfyMain)) {
            $comfyLog = Join-Path $comfyDir "comfyui.log"
            $comfyErr = Join-Path $comfyDir "comfyui.err.log"
            $comfyPidFile = Join-Path $comfyDir "comfyui.pid"
            $comfyProc = $null
            Invoke-WithScopedEnv `
                -SetEnv @{ LLAMA_SERVER_API_KEY = $secrets["LLAMA_SERVER_API_KEY"] } `
                -RemoveEnv @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_API_KEY") `
                -ScriptBlock {
                    $script:comfyProc = Start-Process -FilePath $py `
                        -ArgumentList "`"$comfyMain`" $comfyFlags" `
                        -WorkingDirectory $comfyDir `
                        -WindowStyle Minimized `
                        -RedirectStandardOutput $comfyLog `
                        -RedirectStandardError $comfyErr `
                        -PassThru
                }
            if ($comfyProc) {
                [System.IO.File]::WriteAllText($comfyPidFile, "$($comfyProc.Id)`n", (New-Object System.Text.UTF8Encoding($false)))
                Write-Utf8NoBomLf -Path $llamaKeyHashFile -Content "$curLlamaKeyHash`n"
            }
            $comfyOk = $false
            $comfyMaxWait = if ($BootstrapOnline) { 90 } else { 45 }
            for ($i = 0; $i -lt $comfyMaxWait; $i++) {
                Start-Sleep -Seconds 1
                if (Test-HttpOk "http://127.0.0.1:8188/system_stats") { $comfyOk = $true; break }
            }
            if ($comfyOk) { Write-Host "      [OK] ComfyUI ready (127.0.0.1:8188)" -ForegroundColor Green }
            else          { Write-Host "      [WARN] ComfyUI is still starting (log: $comfyErr)" -ForegroundColor Yellow }
        } else {
            Write-Host "      [WARN] ComfyUI venv or main.py not found under $comfyDir" -ForegroundColor Red
        }
    } else {
        Write-Host "[5/5] ComfyUI is already running (127.0.0.1:8188)" -ForegroundColor Green
    }
} else {
    $stoppedStaleComfy = $false
    $comfyPidFile = Join-Path $comfyDir "comfyui.pid"
    if (Test-Path -LiteralPath $comfyPidFile) {
        $rawPid = "$(Get-Content -LiteralPath $comfyPidFile -Raw -ErrorAction SilentlyContinue)".Trim()
        $parsedPid = 0
        if ([int]::TryParse($rawPid, [ref]$parsedPid) -and $parsedPid -gt 0) {
            $cp = Get-Process -Id $parsedPid -ErrorAction SilentlyContinue
            if ($cp -and $cp.ProcessName -like 'python*') {
                Stop-Process -Id $cp.Id -Force -ErrorAction SilentlyContinue
                $stoppedStaleComfy = $true
                Write-Host "[5/5] Stopped stale ComfyUI PID $($cp.Id) from comfyui.pid (media module disabled)" -ForegroundColor DarkGray
            }
        }
        Remove-Item -LiteralPath $comfyPidFile -Force -ErrorAction SilentlyContinue
    }
    if (-not $stoppedStaleComfy) {
        $staleComfy = Get-NetTCPConnection -LocalPort 8188 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($staleComfy -and $staleComfy.OwningProcess -gt 0) {
            $cp = Get-Process -Id $staleComfy.OwningProcess -ErrorAction SilentlyContinue
            if ($cp -and $cp.ProcessName -like 'python*') {
                Stop-Process -Id $cp.Id -Force -ErrorAction SilentlyContinue
                $stoppedStaleComfy = $true
                Write-Host "[5/5] Stopped stale ComfyUI PID $($cp.Id) (media module disabled)" -ForegroundColor DarkGray
            }
        }
    }
    if (-not $stoppedStaleComfy) {
        Write-Host "[5/5] ComfyUI disabled (media module not active)" -ForegroundColor DarkGray
    }
}

# 7. Status summary.
Write-Host ""
Write-Host "=== Stack status ===" -ForegroundColor Cyan
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    $vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
    Write-Host "GPU VRAM (used / free / total): $vram" -ForegroundColor Cyan
}
$localScheme = if ($lanHttpsEnabled) { "https" } else { "http" }
$localUrl = "${localScheme}://localhost:${webUiPort}"
Write-Host "Web UI (local): $localUrl" -ForegroundColor Green
if ($lanHttpsEnabled) {
    Write-Host "Web UI (LAN):   https://${LanIp}:${webUiPort}" -ForegroundColor Green
}
Write-Host ""

if (-not $NoBrowser) {
    Start-Process $localUrl
}
if ($BootstrapOnline -and $bootstrapFailed) {
    Write-Host "[ERROR] One or more -BootstrapOnline cache/sync steps failed. Resolve the errors above before switching to offline mode." -ForegroundColor Red
    exit 1
}
