param(
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Continue'
Write-Host "=== Lokaler KI-Stack wird gestartet ===" -ForegroundColor Cyan

# 1. VRAM-Hinweis bei aktiver Wallpaper Engine
$wp = Get-Process -Name "wallpaper64", "webwallpaper64" -ErrorAction SilentlyContinue
if ($wp) {
    Write-Host "[HINWEIS] Wallpaper Engine laeuft und belegt ~250-400 MiB VRAM. Fuer max. Puffer ggf. pausieren." -ForegroundColor Yellow
}

# 2. Ollama Host-Server sicherstellen
function Test-HttpOk($url, $timeout = 2) {
    try {
        $r = Invoke-WebRequest -Uri $url -TimeoutSec $timeout -UseBasicParsing -ErrorAction Stop
        return ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400)
    } catch { return $false }
}

if (-not (Test-HttpOk "http://127.0.0.1:11434/api/version")) {
    Write-Host "[1/5] Starte Ollama Server..." -ForegroundColor Yellow
    $ollamaApp = "$env:LOCALAPPDATA\Programs\Ollama\ollama app.exe"
    if (Test-Path $ollamaApp) {
        Start-Process -FilePath $ollamaApp -WindowStyle Minimized
    } else {
        Start-Process -FilePath "ollama" -ArgumentList "serve" -WindowStyle Hidden
    }
    $ok = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 1
        if (Test-HttpOk "http://127.0.0.1:11434/api/version") { $ok = $true; break }
    }
    if ($ok) { Write-Host "      [OK] Ollama bereit (127.0.0.1:11434)" -ForegroundColor Green }
    else     { Write-Host "      [WARN] Ollama antwortet noch nicht auf Port 11434" -ForegroundColor Red }
} else {
    Write-Host "[1/5] Ollama laeuft bereits (127.0.0.1:11434)" -ForegroundColor Green
}

# 2b. llama-server Router Mode (Port 8085 WSL2-only, 0 MiB Idle-VRAM, 5 min Idle-Sleep)
$llamaLauncher = "D:\AI\llama-server\Start-LlamaServer.ps1"
if (Test-Path $llamaLauncher) {
    if (-not (Test-HttpOk "http://127.0.0.1:8085/health")) {
        Write-Host "[2/5] Starte llama-server Router Mode (Port 8085, 0 MiB Idle-VRAM)..." -ForegroundColor Yellow
        & $llamaLauncher -Silent
    } else {
        Write-Host "[2/5] llama-server laeuft bereits (127.0.0.1:8085)" -ForegroundColor Green
    }
}

# 3. Docker Desktop starten & warten
Write-Host "[3/5] Starte Docker Desktop (WSL2 8 GB Limit)..." -ForegroundColor Yellow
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
    Write-Host "      [OK] Docker Engine bereit" -ForegroundColor Green
} else {
    Write-Host "      [FEHLER] Docker Engine konnte nicht gestartet werden!" -ForegroundColor Red
    exit 1
}

# 4. Open WebUI + Caddy + Speaches (STT/TTS) + TTS-Router + Jupyter + MCP-Tools + SearXNG + Docling starten
Write-Host "[4/5] Starte Docker-Stack (Open WebUI, Caddy, Voice, Jupyter, MCP, SearXNG, Docling)..." -ForegroundColor Yellow
Push-Location "D:\AI\open-webui"
docker compose up -d --build --remove-orphans
Pop-Location
docker exec open-webui python3 /app/sync_webui_config.py *> $null

# 5. Natives ComfyUI (CUDA Windows, Port 8188 via Firewall WSL2-only + SageAttention + 0.4 GB Reserve + Fail-Safe VRAM-Guard) starten
if (-not (Test-HttpOk "http://127.0.0.1:8188/system_stats")) {
    Write-Host "[5/5] Starte natives ComfyUI (Port 8188, SageAttention + Dynamic-VRAM + Fail-Safe VRAM-Guard)..." -ForegroundColor Yellow
    $py = "D:\AI\ComfyUI\.venv\Scripts\python.exe"
    if (Test-Path $py) {
        Start-Process -FilePath $py `
            -ArgumentList "main.py --listen 0.0.0.0 --port 8188 --reserve-vram 0.4 --use-sage-attention --preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata" `
            -WorkingDirectory "D:\AI\ComfyUI" `
            -WindowStyle Minimized `
            -RedirectStandardOutput "D:\AI\ComfyUI\comfyui.log" `
            -RedirectStandardError "D:\AI\ComfyUI\comfyui.err.log"
        $comfyOk = $false
        for ($i = 0; $i -lt 45; $i++) {
            Start-Sleep -Seconds 1
            if (Test-HttpOk "http://127.0.0.1:8188/system_stats") { $comfyOk = $true; break }
        }
        if ($comfyOk) { Write-Host "      [OK] ComfyUI bereit (127.0.0.1:8188)" -ForegroundColor Green }
        else          { Write-Host "      [WARN] ComfyUI startet noch (Log: D:\AI\ComfyUI\comfyui.err.log)" -ForegroundColor Yellow }
    } else {
        Write-Host "      [WARN] ComfyUI venv nicht gefunden unter $py" -ForegroundColor Red
    }
} else {
    Write-Host "[5/5] ComfyUI laeuft bereits (127.0.0.1:8188)" -ForegroundColor Green
}

# 6. Status-Zusammenfassung
Write-Host ""
Write-Host "=== KI-Stack Status ===" -ForegroundColor Cyan
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
$vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
Write-Host "GPU VRAM (Belegt / Frei / Gesamt): $vram" -ForegroundColor Cyan
Write-Host "Web-UI (PC):    https://localhost:3000" -ForegroundColor Green
Write-Host "Web-UI (LAN):   https://ai-workstation.local:3000" -ForegroundColor Green
Write-Host ""

if (-not $NoBrowser) {
    Start-Process "https://localhost:3000"
}
