param(
    [switch]$NoBrowser,
    [switch]$Rebuild,
    [switch]$BootstrapOnline,
    [switch]$AcceptUnprotectedBackends,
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
$lanHttpsEnabled = ($modules -contains "lan-https")
$heavyLlmEnabled = ($modules -contains "heavy-llm")
$mediaEnabled = ($modules -contains "media")
$lowRamMode = ($envMap.ContainsKey("LOW_RAM_MODE") -and $envMap["LOW_RAM_MODE"] -match '^(?i:1|true|yes)$')
$startFailures = New-Object System.Collections.Generic.List[string]

# Warn and back up before sync if installed stack_version differs from repo version (Step 17)
$repoStackVersion = Get-RepoStackVersion -RootDir $RootDir
$stackCfgPath = Join-Path $RootDir "stack.config.json"
$versionChanged = $false
if (Test-Path -LiteralPath $stackCfgPath) {
    try {
        $stCfg = Get-Content -LiteralPath $stackCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $installedVer = if ($stCfg.PSObject.Properties["stack_version"] -and $stCfg.stack_version) { [string]$stCfg.stack_version } else { "" }
        if ($installedVer -and $repoStackVersion -and ($installedVer -ne $repoStackVersion)) {
            $versionChanged = $true
            Write-Host "[UPGRADE] Installed stack_version ($installedVer) differs from repo version ($repoStackVersion)." -ForegroundColor Yellow
            Write-Host "          Recommended: powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Setup-AI-Workstation.ps1 -Phase upgrade -RootDir `"$RootDir`" -Approved" -ForegroundColor Yellow
        }
    } catch {}
}
$webUiPort = if ($envMap.ContainsKey("WEBUI_PORT") -and -not [string]::IsNullOrWhiteSpace($envMap["WEBUI_PORT"])) { $envMap["WEBUI_PORT"] } else { "3000" }
if ([string]::IsNullOrWhiteSpace($LanIp)) {
    $LanIp = if ($envMap.ContainsKey("LAN_IP") -and -not [string]::IsNullOrWhiteSpace($envMap["LAN_IP"])) { $envMap["LAN_IP"] } else { '192.168.1.100' }
}
$adminExists = Test-AdminExists -DockerDir $dockerDir
$composePlan = Resolve-EffectiveComposePlan `
    -DockerDir $dockerDir `
    -Modules $modules `
    -WebUiPort $webUiPort `
    -AdminExists $adminExists `
    -LowRamMode $lowRamMode `
    -BootstrapOnline ([bool]$BootstrapOnline)
$activeProfiles = @($composePlan.ActiveProfiles)
$composeFileArgs = @($composePlan.ComposeFileArgs)
$effectiveLanHttps = [bool]$composePlan.EffectiveLanHttps
Write-Host "Active modules: $($modules -join ', ')" -ForegroundColor DarkCyan
if (-not [string]::IsNullOrWhiteSpace($composePlan.Notice)) {
    Write-Host "[SECURITY] $($composePlan.Notice)" -ForegroundColor Yellow
}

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

$backendBind = Get-StoredBackendBind -RootDir $RootDir
if ($backendBind -eq "0.0.0.0" -and (-not $AcceptUnprotectedBackends) -and (-not (Test-BackendFirewallRules))) {
    Write-Host "[ERROR] backend_bind is 0.0.0.0, but AI-Stack:* Windows Firewall block rules for ports 11434, 8188, and 8085 are missing. Run scripts\harden_firewall.ps1 as Administrator first (or pass -AcceptUnprotectedBackends)." -ForegroundColor Red
    exit 1
}

# 2. Ensure Ollama host server is running on the configured bind address ($backendBind:11434).
$ollamaRunning = Test-HttpOk "http://127.0.0.1:11434/api/version"
$ollamaNeedsBindRestart = $false
if ($ollamaRunning -and $backendBind -eq "0.0.0.0") {
    $ollamaListeners = @(
        try {
            [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
                Where-Object { $_.Port -eq 11434 } |
                ForEach-Object { $_.Address.ToString() }
        } catch { @() }
    )
    if ($ollamaListeners.Count -gt 0 -and -not ($ollamaListeners | Where-Object { $_ -in @("0.0.0.0", "::") })) {
        $ollamaNeedsBindRestart = $true
        Write-Host "[1/5] Ollama is bound to loopback only ($($ollamaListeners -join ', ')); restarting on ${backendBind}:11434 for Docker/WSL2..." -ForegroundColor Yellow
        Get-Process -Name "ollama", "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }
}
if (-not $ollamaRunning -or $ollamaNeedsBindRestart) {
    if (-not $ollamaNeedsBindRestart) { Write-Host "[1/5] Starting Ollama server (${backendBind}:11434)..." -ForegroundColor Yellow }
    $ok = Start-OllamaHost -RootDir $RootDir -BindAddress $backendBind -TimeoutSeconds 30 -Restart:$ollamaNeedsBindRestart
    if ($ok) { Write-Host "      [OK] Ollama ready (${backendBind}:11434)" -ForegroundColor Green }
    else     { Write-Host "      [WARN] Ollama is not responding yet on port 11434" -ForegroundColor Red }
} else {
    Write-Host "[1/5] Ollama is already running (${backendBind}:11434)" -ForegroundColor Green
}

# Compute llama-server API key hash once for both Step [2/5] (llama-server) and Step [5/5] (ComfyUI)
$shaLlamaKey = [System.Security.Cryptography.SHA256]::Create()
$curLlamaKeyHash = ([BitConverter]::ToString($shaLlamaKey.ComputeHash([System.Text.Encoding]::UTF8.GetBytes([string]$secrets["LLAMA_SERVER_API_KEY"]))) -replace '-', '').ToLowerInvariant()
$shaLlamaKey.Dispose()

# 3. Ensure llama-server router mode is running (only when heavy-llm module is enabled).
if ($heavyLlmEnabled) {
    if (Test-Path $llamaLauncher) {
        $llamaRouterKeyHashFile = Join-Path $paths.LlamaDir ".last_llama_key_hash"
        $prevLlamaRouterKeyHash = if (Test-Path -LiteralPath $llamaRouterKeyHashFile) { (Get-Content -LiteralPath $llamaRouterKeyHashFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
        $llamaUp = Test-HttpOk "http://127.0.0.1:8085/health"
        if ($llamaUp -and $prevLlamaRouterKeyHash -ne "" -and $prevLlamaRouterKeyHash -ne $curLlamaKeyHash) {
            Write-Host "[2/5] LLAMA_SERVER_API_KEY rotated; restarting llama-server..." -ForegroundColor Yellow
            Get-Process -Name "llama-server" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
            $llamaUp = Test-HttpOk "http://127.0.0.1:8085/health"
        }
        if (-not $llamaUp) {
            Write-Host "[2/5] Starting llama-server router (port 8085, 0 MiB idle VRAM)..." -ForegroundColor Yellow
            try {
                & $llamaLauncher -Silent -ApiKey $secrets["LLAMA_SERVER_API_KEY"] -BindAddress $backendBind -AcceptUnprotectedBackends:$AcceptUnprotectedBackends
                Write-Utf8NoBomLf -Path $llamaRouterKeyHashFile -Content "$curLlamaKeyHash`n"
            } catch {
                Write-Host "      [WARN] llama-server skipped: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        } else {
            if ($prevLlamaRouterKeyHash -eq "") { Write-Utf8NoBomLf -Path $llamaRouterKeyHashFile -Content "$curLlamaKeyHash`n" }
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

# 4b. Auto-rebuild local Docker images when their build context hash changed or image is missing (Step 16).
$lastBuildHashFile = Join-Path $dockerDir ".last_build_hash"
$buildHashes = [ordered]@{}
if (Test-Path -LiteralPath $lastBuildHashFile) {
    try {
        $bhObj = Get-Content -LiteralPath $lastBuildHashFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($bp in $bhObj.PSObject.Properties) { $buildHashes[$bp.Name] = [string]$bp.Value }
    } catch {}
}
$localBuildServices = @()
if ($activeProfiles -contains "voice") {
    $localBuildServices += @{ Service = "tts-router"; Image = "local/tts-router:2.1"; Context = (Join-Path $dockerDir "tts-router") }
}
if ($activeProfiles -contains "sandbox") {
    $localBuildServices += @{ Service = "mcp-web"; Image = "local/mcp-tools:1.2"; Context = (Join-Path $dockerDir "mcp-tools") }
    $localBuildServices += @{ Service = "jupyter"; Image = "local/jupyter-sandbox:1.0"; Context = (Join-Path $dockerDir "jupyter") }
}
$builtContextHashes = @{}
if (-not $Rebuild) {
    foreach ($svc in $localBuildServices) {
        $ctxHash = Get-BuildContextHash -ContextDir $svc.Context
        if ([string]::IsNullOrWhiteSpace($ctxHash)) { continue }
        $prevHash = if ($buildHashes.Contains($svc.Service)) { $buildHashes[$svc.Service] } else { "" }
        & docker image inspect $svc.Image *> $null
        $imgExists = ($LASTEXITCODE -eq 0)
        if ((-not $imgExists) -or ($prevHash -ne $ctxHash)) {
            if ($builtContextHashes.ContainsKey($svc.Image) -and $builtContextHashes[$svc.Image] -eq $ctxHash) {
                $buildHashes[$svc.Service] = $ctxHash
                continue
            }
            Write-Host "      [BUILD] Context changed or image missing for $($svc.Service) ($($svc.Image)); rebuilding..." -ForegroundColor Cyan
            $bExit = 1
            Invoke-WithScopedEnv -SetEnv $composeEnv -RemoveEnv @("COMPOSE_PROFILES") -ScriptBlock {
                Push-Location $dockerDir
                & docker compose @composeFileArgs build $svc.Service
                $script:bExit = $LASTEXITCODE
                Pop-Location
            }
            if ($bExit -eq 0) {
                $buildHashes[$svc.Service] = $ctxHash
                $builtContextHashes[$svc.Image] = $ctxHash
            } elseif ($imgExists) {
                $msg = "Image build failed for $($svc.Service) (exit $bExit); starting stale existing image $($svc.Image)."
                Write-Host "      [WARN] $msg" -ForegroundColor Yellow
                $startFailures.Add($msg)
            } else {
                $msg = "Image build failed for $($svc.Service) (exit $bExit) and no existing image $($svc.Image) found."
                Write-Host "      [ERROR] $msg" -ForegroundColor Red
                $startFailures.Add($msg)
            }
        }
    }
    if ($buildHashes.Count -gt 0) {
        Write-Utf8NoBomLf -Path $lastBuildHashFile -Content (($buildHashes | ConvertTo-Json -Depth 3) + "`n")
    }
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
if (-not [string]::IsNullOrWhiteSpace($composePlan.CorsOverride)) {
    $composeEnv["CORS_ALLOW_ORIGIN"] = $composePlan.CorsOverride
}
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
if ($Rebuild) {
    foreach ($svc in $localBuildServices) {
        $ctxHash = Get-BuildContextHash -ContextDir $svc.Context
        if (-not [string]::IsNullOrWhiteSpace($ctxHash)) { $buildHashes[$svc.Service] = $ctxHash }
    }
    if ($buildHashes.Count -gt 0) {
        Write-Utf8NoBomLf -Path $lastBuildHashFile -Content (($buildHashes | ConvertTo-Json -Depth 3) + "`n")
    }
}

# Reconcile deactivated profile containers so disabling a module stops/removes its stale container.
$profileContainerMap = @{
    "rag"       = @("open-webui-docling")
    "search"    = @("open-webui-searxng")
    "voice"     = @("open-webui-speaches", "open-webui-tts-router")
    "sandbox"   = @("open-webui-jupyter", "open-webui-mcp-web", "open-webui-mcp-workspace", "open-webui-mcp-tools")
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
            Write-Host "      [BOOTSTRAP] Pre-caching Docling models while bootstrap_net is attached..." -ForegroundColor DarkCyan
            $docOut = docker exec open-webui-docling docling-tools models download 2>&1
            if ($LASTEXITCODE -eq 0) { Write-Host "      [OK]   Cached Docling models" -ForegroundColor Green }
            else { Write-Host "      [WARN] docling-tools models download returned exit ${LASTEXITCODE}: $($docOut -join ' ')" -ForegroundColor Yellow }

            $rerankModel = if ($envMap.ContainsKey("RAG_RERANKING_MODEL")) { $envMap["RAG_RERANKING_MODEL"].Trim() } else { "BAAI/bge-reranker-v2-m3" }
            if ($lowRamMode -or [string]::IsNullOrWhiteSpace($rerankModel)) {
                Write-Host "      [BOOTSTRAP] Skipping reranker download (LOW_RAM_MODE=$lowRamMode, RAG_RERANKING_MODEL='$rerankModel')." -ForegroundColor DarkGray
            } else {
                Write-Host "      [BOOTSTRAP] Pre-caching $rerankModel into /app/backend/data/cache/embedding/models..." -ForegroundColor DarkCyan
                $rrOut = docker exec -e HF_HUB_OFFLINE=0 -e TRANSFORMERS_OFFLINE=0 open-webui python3 -c "from huggingface_hub import snapshot_download; snapshot_download('BAAI/bge-reranker-v2-m3', cache_dir='/app/backend/data/cache/embedding/models')" 2>&1
                if ($LASTEXITCODE -eq 0) { Write-Host "      [OK]   Cached $rerankModel" -ForegroundColor Green }
                else { $bootstrapFailed = $true; Write-Host "      [ERROR] Failed to cache $rerankModel (exit $LASTEXITCODE): $($rrOut -join ' ')" -ForegroundColor Red }
            }
        }
    }
    if ($effectiveLanHttps) {
        $caddyDataDir = Join-Path $dockerDir "caddy\data"
        $caddyRoot = Join-Path $caddyDataDir "caddy\pki\authorities\local\root.crt"
        $caDest = Join-Path $dockerDir "caddy-root-ca.crt"
        $caExported = $false
        for ($i = 0; $i -lt 15; $i++) {
            if (Test-Path -LiteralPath $caddyRoot) {
                Copy-Item -LiteralPath $caddyRoot -Destination $caDest -Force
                $caExported = $true
                break
            }
            Start-Sleep -Seconds 2
        }
        if ($caExported) {
            if (Test-Path -LiteralPath $caddyDataDir) {
                try {
                    & icacls $caddyDataDir /inheritance:r /grant:r "${env:USERNAME}:(OI)(CI)F" "SYSTEM:(OI)(CI)F" *> $null
                } catch {}
            }
            Write-Host "      [OK]   Exported caddy-root-ca.crt (trust on Windows via: Import-Certificate -FilePath `"$caDest`" -CertStoreLocation Cert:\CurrentUser\Root)" -ForegroundColor Green
        } else {
            Write-Host "      [WARN] Caddy local PKI root.crt did not appear within 30s; check 'docker logs open-webui-caddy'." -ForegroundColor Yellow
        }
    }
    if ($versionChanged) {
        try {
            $bakVer = Backup-StackState -RootDir $RootDir
            Write-Host "      [BACKUP] Backed up state before version-change sync: $($bakVer.backup_dir)" -ForegroundColor Cyan
        } catch {
            Write-Host "      [WARN] Pre-sync backup failed: $($_.Exception.Message)" -ForegroundColor Yellow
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
        if (($prevHash -ne "" -and $prevHash -ne $curHash) -or $deactivatedRemoved) {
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
        $syncFailMsg = "sync_webui_config.py failed (exit $LASTEXITCODE): $($syncOutput -join ' ')"
        $startFailures.Add($syncFailMsg)
        if ($BootstrapOnline) { $bootstrapFailed = $true }
        Write-Host "      [WARN] $syncFailMsg" -ForegroundColor Red
    }
} else {
    $healthFailMsg = "Open WebUI did not pass /health within $($webuiMaxChecks * 2)s; skipped sync_webui_config.py"
    $startFailures.Add($healthFailMsg)
    if ($BootstrapOnline) { $bootstrapFailed = $true }
    Write-Host "      [WARN] $healthFailMsg" -ForegroundColor Yellow
}

# 6. Start native ComfyUI (only when media module is enabled) with ONLY LLAMA_SERVER_API_KEY.
if ($mediaEnabled) {
    $llamaKeyHashFile = Join-Path $comfyDir ".last_llama_key_hash"
    $prevLlamaKeyHash = if (Test-Path -LiteralPath $llamaKeyHashFile) { (Get-Content -LiteralPath $llamaKeyHashFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
    $comfyRunning = Test-HttpOk "http://127.0.0.1:8188/system_stats"
    if ($comfyRunning -and $prevLlamaKeyHash -ne "" -and $prevLlamaKeyHash -ne $curLlamaKeyHash) {
        Write-Host "[5/5] LLAMA_SERVER_API_KEY rotated; restarting ComfyUI so ollama_vram_guard picks up the new key..." -ForegroundColor Yellow
        $null = Stop-ComfyUiProcess -ComfyDir $comfyDir
        Start-Sleep -Seconds 2
        $comfyRunning = Test-HttpOk "http://127.0.0.1:8188/system_stats"
    }
    if (-not $comfyRunning) {
        $rawComfyFlags = if ($envMap.ContainsKey("COMFYUI_FLAGS") -and -not [string]::IsNullOrWhiteSpace($envMap["COMFYUI_FLAGS"])) {
            $envMap["COMFYUI_FLAGS"]
        } else {
            "--port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
        }
        $comfyFlags = Set-ComfyListenFlag -Flags $rawComfyFlags -BindAddress $backendBind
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
    $stoppedPids = @(Stop-ComfyUiProcess -ComfyDir $comfyDir)
    if ($stoppedPids.Count -gt 0) {
        Write-Host "[5/5] Stopped stale ComfyUI PID(s) $($stoppedPids -join ', ') (media module disabled)" -ForegroundColor DarkGray
    } else {
        Write-Host "[5/5] ComfyUI disabled (media module not active)" -ForegroundColor DarkGray
    }
}

# 7. Verify all expected active-profile containers are running (Step 18).
$expectedRunContainers = New-Object System.Collections.Generic.List[string]
$expectedRunContainers.Add("open-webui")
if ($activeProfiles -contains "rag") { $expectedRunContainers.Add("open-webui-docling") }
if ($activeProfiles -contains "search") { $expectedRunContainers.Add("open-webui-searxng") }
if ($activeProfiles -contains "voice") { $expectedRunContainers.Add("open-webui-speaches"); $expectedRunContainers.Add("open-webui-tts-router") }
if ($activeProfiles -contains "sandbox") { $expectedRunContainers.Add("open-webui-jupyter"); $expectedRunContainers.Add("open-webui-mcp-web"); $expectedRunContainers.Add("open-webui-mcp-workspace") }
if ($activeProfiles -contains "lan-https") { $expectedRunContainers.Add("open-webui-caddy") }
foreach ($ec in $expectedRunContainers) {
    $ecStatus = (& docker inspect -f "{{.State.Status}}" $ec 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0 -or "$ecStatus".Trim() -ne "running") {
        $startFailures.Add("Expected container not running: $ec (status='$ecStatus')")
    }
}

# 8. Status summary & honest exit code (Step 18).
Write-Host ""
Write-Host "=== Stack status ===" -ForegroundColor Cyan
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    $vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
    Write-Host "GPU VRAM (used / free / total): $vram" -ForegroundColor Cyan
}
$localScheme = if ($effectiveLanHttps) { "https" } else { "http" }
$localUrl = "${localScheme}://localhost:${webUiPort}"
Write-Host "Web UI (local): $localUrl" -ForegroundColor Green
if ($effectiveLanHttps) {
    Write-Host "Web UI (LAN):   https://${LanIp}:${webUiPort}" -ForegroundColor Green
} elseif ($lanHttpsEnabled) {
    Write-Host "Web UI (LAN):   [HELD OFF until admin account is created at $localUrl]" -ForegroundColor Yellow
}
Write-Host ""

if (-not $NoBrowser) {
    Start-Process $localUrl
}
if ($BootstrapOnline -and $bootstrapFailed) {
    $startFailures.Add("One or more -BootstrapOnline cache/sync steps failed.")
}
if ($startFailures.Count -gt 0) {
    Write-Host "[ERROR] Stack startup finished with $($startFailures.Count) failure(s):" -ForegroundColor Red
    foreach ($sf in $startFailures) {
        Write-Host "  - $sf" -ForegroundColor Red
    }
    exit 1
}
exit 0
