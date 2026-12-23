param(
    [switch]$KeepOllama
)

$ErrorActionPreference = 'Continue'
Write-Host "=== Lokaler KI-Stack wird komplett beendet (0 MB RAM/VRAM Gaming-Modus) ===" -ForegroundColor Cyan

# 1. Alle geladenen Ollama-Modelle sauber aus dem VRAM entladen
Write-Host "[1/6] Entlade aktive Ollama-Modelle aus VRAM..." -ForegroundColor Yellow
try {
    $ps = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/ps" -TimeoutSec 2 -ErrorAction Stop
    foreach ($m in $ps.models) {
        $name = $m.name
        try {
            Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/generate" -Method Post -ContentType "application/json" `
                -Body (@{ model = $name; keep_alive = 0 } | ConvertTo-Json) -TimeoutSec 5 | Out-Null
        } catch {
            try {
                Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/embed" -Method Post -ContentType "application/json" `
                    -Body (@{ model = $name; input = ""; keep_alive = 0 } | ConvertTo-Json) -TimeoutSec 5 | Out-Null
            } catch {}
        }
        Write-Host "      Entladen: $name" -ForegroundColor DarkGray
    }
} catch {}

if (-not $KeepOllama) {
    Get-Process -Name "ollama", "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Write-Host "      [OK] Ollama Daemon beendet" -ForegroundColor Green
}

# 1b. llama-server Modelle entladen und Prozess beenden
Write-Host "[2/6] Beende llama-server Router..." -ForegroundColor Yellow
try {
    $llamaHdrs = @{ Authorization = "Bearer local-llama-key" }
    $lm = Invoke-RestMethod -Uri "http://127.0.0.1:8085/models" -Headers $llamaHdrs -TimeoutSec 2 -ErrorAction Stop
    foreach ($entry in $lm.data) {
        if ($entry.id) {
            try {
                Invoke-RestMethod -Uri "http://127.0.0.1:8085/models/unload" -Method Post -Headers $llamaHdrs -ContentType "application/json" `
                    -Body (@{ model = $entry.id } | ConvertTo-Json) -TimeoutSec 5 | Out-Null
            } catch {}
        }
    }
} catch {}
$llamaProcs = Get-Process -Name "llama-server" -ErrorAction SilentlyContinue
if ($llamaProcs) {
    $llamaProcs | Stop-Process -Force -ErrorAction SilentlyContinue
    Write-Host "      [OK] llama-server beendet" -ForegroundColor Green
}

# 2. Natives ComfyUI sauber beenden
Write-Host "[3/6] Beende ComfyUI..." -ForegroundColor Yellow
$comfyProcs = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -match 'ComfyUI' -or $_.ExecutablePath -like 'D:\AI\ComfyUI\*'
}
foreach ($p in $comfyProcs) {
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Host "      [OK] ComfyUI PID $($p.ProcessId) beendet" -ForegroundColor Green
}

# 3. Docker Compose Stack herunterfahren
Write-Host "[4/6] Stoppe Docker-Container (Open WebUI, Caddy, Voice, SearXNG, Docling)..." -ForegroundColor Yellow
docker info *> $null
if ($LASTEXITCODE -eq 0) {
    Push-Location "D:\AI\open-webui"
    docker compose down
    Pop-Location
}

# 4. Docker Desktop beenden
Write-Host "[5/6] Stoppe Docker Desktop..." -ForegroundColor Yellow
docker desktop stop *> $null
Start-Sleep -Seconds 2
Get-Process -Name "Docker Desktop", "com.docker.backend" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

# 5. WSL2 komplett herunterfahren (gibt 100% RAM frei)
Write-Host "[6/6] Fahre WSL2 herunter (wsl --shutdown)..." -ForegroundColor Yellow
wsl --shutdown
Start-Sleep -Seconds 2

Write-Host ""
Write-Host "=== Gaming-/Idle-Zustand verifiziert ===" -ForegroundColor Green
$vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
Write-Host "GPU VRAM (Belegt / Frei / Gesamt): $vram" -ForegroundColor Cyan
wsl --list --running
