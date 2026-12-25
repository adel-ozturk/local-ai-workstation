param(
    [switch]$NoBrowser,
    [switch]$Rebuild,
    [string]$RootDir = "",
    [string]$LanIp = '192.168.1.100'
)

$ErrorActionPreference = 'Continue'
Write-Host "=== Starting local AI stack ===" -ForegroundColor Cyan

$commonMod = if (Test-Path (Join-Path $PSScriptRoot "Common.psm1")) {
    Join-Path $PSScriptRoot "Common.psm1"
} else {
    Join-Path $PSScriptRoot "scripts\Common.psm1"
}
Import-Module $commonMod -Force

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

# 2. Ensure Ollama host server is running.
if (-not (Test-HttpOk "http://127.0.0.1:11434/api/version")) {
    Write-Host "[1/5] Starting Ollama server..." -ForegroundColor Yellow
    $ollamaApp = "$env:LOCALAPPDATA\Programs\Ollama\ollama app.exe"
    Invoke-WithScopedEnv -SetEnv @{ OLLAMA_HOST = "0.0.0.0:11434" } -RemoveEnv @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY", "LLAMA_API_KEY") -ScriptBlock {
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
    if ($ok) { Write-Host "      [OK] Ollama ready (127.0.0.1:11434)" -ForegroundColor Green }
    else     { Write-Host "      [WARN] Ollama is not responding yet on port 11434" -ForegroundColor Red }
} else {
    Write-Host "[1/5] Ollama is already running (127.0.0.1:11434)" -ForegroundColor Green
}

# 3. Ensure llama-server router mode is running (non-fatal if llama-server binary is not installed yet).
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

# 4. Start Docker Desktop and wait for the engine.
Write-Host "[3/5] Starting Docker Desktop (WSL2 8 GB limit)..." -ForegroundColor Yellow
$dockerReady = $false
try {
    docker info *> $null
    if ($LASTEXITCODE -eq 0) { $dockerReady = $true }
} catch {}

if (-not $dockerReady) {
    docker desktop start | Out-Null
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 2
        docker info *> $null
        if ($LASTEXITCODE -eq 0) { $dockerReady = $true; break }
    }
}
if ($dockerReady) {
    Write-Host "      [OK] Docker engine ready" -ForegroundColor Green
} else {
    Write-Host "      [ERROR] Could not start Docker engine." -ForegroundColor Red
    exit 1
}

# 5. Start Docker Compose stack with secrets scoped strictly to the compose invocation.
Write-Host "[4/5] Starting Docker stack ($dockerDir)..." -ForegroundColor Yellow
$composeArgs = @("compose", "up", "-d", "--remove-orphans")
if ($Rebuild) { $composeArgs += "--build" }

$composeExit = 1
Invoke-WithScopedEnv -SetEnv $secrets -ScriptBlock {
    Push-Location $dockerDir
    & docker @composeArgs
    $script:composeExit = $LASTEXITCODE
    Pop-Location
}
if ($composeExit -ne 0) {
    Write-Host "      [ERROR] docker compose up failed (exit $composeExit). Aborting startup." -ForegroundColor Red
    exit $composeExit
}

$webuiReady = $false
for ($i = 0; $i -lt 30; $i++) {
    docker exec open-webui python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=2)" *> $null
    if ($LASTEXITCODE -eq 0) {
        $webuiReady = $true
        break
    }
    Start-Sleep -Seconds 2
}

if ($webuiReady) {
    $syncOutput = docker exec open-webui python3 /app/sync_webui_config.py 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "      $($syncOutput -join ' ')" -ForegroundColor Green
    } else {
        Write-Host "      [WARN] sync_webui_config.py failed (exit $LASTEXITCODE): $($syncOutput -join ' ')" -ForegroundColor Red
    }
} else {
    Write-Host "      [WARN] Open WebUI did not pass /health within 60s; skipped sync_webui_config.py" -ForegroundColor Yellow
}

# 6. Start native ComfyUI with ONLY LLAMA_SERVER_API_KEY (never WEBUI_SECRET_KEY or JUPYTER_TOKEN).
if (-not (Test-HttpOk "http://127.0.0.1:8188/system_stats")) {
    Write-Host "[5/5] Starting native ComfyUI (port 8188, SageAttention, 0.4 GB reserve)..." -ForegroundColor Yellow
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
                    -ArgumentList "`"$comfyMain`" --listen 0.0.0.0 --port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata" `
                    -WorkingDirectory $comfyDir `
                    -WindowStyle Minimized `
                    -RedirectStandardOutput $comfyLog `
                    -RedirectStandardError $comfyErr `
                    -PassThru
            }
        if ($comfyProc) {
            [System.IO.File]::WriteAllText($comfyPidFile, "$($comfyProc.Id)`n", (New-Object System.Text.UTF8Encoding($false)))
        }
        $comfyOk = $false
        for ($i = 0; $i -lt 45; $i++) {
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

# 7. Status summary.
Write-Host ""
Write-Host "=== Stack status ===" -ForegroundColor Cyan
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    $vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
    Write-Host "GPU VRAM (used / free / total): $vram" -ForegroundColor Cyan
}
Write-Host "Web UI (local): https://localhost:3000" -ForegroundColor Green
Write-Host "Web UI (LAN):   https://${LanIp}:3000" -ForegroundColor Green
Write-Host ""

if (-not $NoBrowser) {
    Start-Process "https://localhost:3000"
}
