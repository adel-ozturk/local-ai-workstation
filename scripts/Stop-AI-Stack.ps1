param(
    [switch]$KeepOllama,
    [switch]$ForceWslShutdown,
    [switch]$ForceDockerStop,
    [string]$RootDir = ""
)

$ErrorActionPreference = 'Continue'

function Test-HasExternalDockerContainers {
    param(
        [string[]]$RunningContainers = @()
    )
    $stackNames = if (Get-Command Get-ExpectedStackContainers -ErrorAction SilentlyContinue) {
        @(Get-ExpectedStackContainers -IncludeLegacy)
    } else {
        @("open-webui", "open-webui-docling", "open-webui-searxng", "open-webui-speaches", "open-webui-tts-router", "open-webui-jupyter", "open-webui-mcp-web", "open-webui-mcp-workspace", "open-webui-mcp-tools", "open-webui-caddy")
    }
    $external = @($RunningContainers | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and ($stackNames -notcontains $_.Trim()) })
    return $external
}

Write-Host "=== Stopping local AI stack (freeing RAM and VRAM) ===" -ForegroundColor Cyan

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

$envMap = Read-DotEnvFile -EnvPath $paths.EnvFile
$llamaApiKey = if ($envMap.ContainsKey("LLAMA_SERVER_API_KEY")) {
    $envMap["LLAMA_SERVER_API_KEY"]
} else {
    $env:LLAMA_SERVER_API_KEY
}

# 1. Unload active Ollama models from VRAM.
Write-Host "[1/6] Unloading active Ollama models..." -ForegroundColor Yellow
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
        Write-Host "      Unloaded: $name" -ForegroundColor DarkGray
    }
} catch {}

if (-not $KeepOllama) {
    Get-Process -Name "ollama", "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Write-Host "      [OK] Ollama stopped" -ForegroundColor Green
}

# 2. Unload llama-server models and stop the router process.
Write-Host "[2/6] Stopping llama-server router..." -ForegroundColor Yellow
if (-not [string]::IsNullOrWhiteSpace($llamaApiKey)) {
    try {
        $llamaHdrs = @{ Authorization = "Bearer $llamaApiKey" }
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
} else {
    Write-Host "      [NOTE] LLAMA_SERVER_API_KEY not set; skipping graceful /models/unload" -ForegroundColor DarkGray
}
# Stop ONLY the llama-server.exe launched from this install's llama-server folder
$expectedLlamaExe = [System.IO.Path]::GetFullPath((Join-Path $paths.LlamaDir "llama-server.exe"))
$stoppedLlama = $false
try {
    $llamaWmi = @(Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction Stop)
    foreach ($lp in $llamaWmi) {
        if ($lp.ExecutablePath -and ([System.IO.Path]::GetFullPath($lp.ExecutablePath) -ieq $expectedLlamaExe)) {
            Stop-Process -Id $lp.ProcessId -Force -ErrorAction SilentlyContinue
            $stoppedLlama = $true
        }
    }
} catch {
    foreach ($lp in @(Get-Process -Name "llama-server" -ErrorAction SilentlyContinue)) {
        try {
            if ($lp.Path -and ([System.IO.Path]::GetFullPath($lp.Path) -ieq $expectedLlamaExe)) {
                Stop-Process -Id $lp.Id -Force -ErrorAction SilentlyContinue
                $stoppedLlama = $true
            }
        } catch {}
    }
}
if ($stoppedLlama) {
    Write-Host "      [OK] llama-server stopped ($expectedLlamaExe)" -ForegroundColor Green
}

# 3. Stop native ComfyUI (PID file + port 8188 listener + exact main.py --port 8188 match).
Write-Host "[3/6] Stopping ComfyUI..." -ForegroundColor Yellow
foreach ($targetPid in @(Stop-ComfyUiProcess -ComfyDir $comfyDir)) {
    Write-Host "      [OK] ComfyUI PID $targetPid stopped" -ForegroundColor Green
}

# 4. Bring down Docker Compose stack across all profiles.
Write-Host "[4/6] Stopping Docker containers..." -ForegroundColor Yellow
docker info *> $null
if ($LASTEXITCODE -eq 0) {
    Push-Location $dockerDir
    docker compose --profile '*' down
    Pop-Location
}

# 5. Stop Docker Desktop gracefully (skip if other non-stack containers are running unless -ForceDockerStop).
Write-Host "[5/6] Stopping Docker Desktop..." -ForegroundColor Yellow
$runningContainers = @(& docker ps --format "{{.Names}}" 2>$null)
$externalContainers = @(Test-HasExternalDockerContainers -RunningContainers $runningContainers)
if ($externalContainers.Count -gt 0 -and (-not $ForceDockerStop)) {
    Write-Host "      [NOTE] Leaving Docker Desktop running because non-stack container(s) are active: $($externalContainers -join ', '). Pass -ForceDockerStop to stop anyway." -ForegroundColor Yellow
} else {
    docker desktop stop *> $null
    $dockerExited = $false
    for ($i = 0; $i -lt 25; $i++) {
        $stillRunning = Get-Process -Name "Docker Desktop", "com.docker.backend" -ErrorAction SilentlyContinue
        if (-not $stillRunning) {
            $dockerExited = $true
            break
        }
        Start-Sleep -Seconds 1
    }
    if (-not $dockerExited) {
        Write-Host "      [WARN] Docker Desktop did not exit within 25s; forcing remaining processes." -ForegroundColor Yellow
        Get-Process -Name "Docker Desktop", "com.docker.backend" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
}

# 6. Shut down WSL2 to release cached RAM (skip if non-Docker dev distros are active unless -ForceWslShutdown).
$runningDistros = @()
$rawRunningDistros = @(& wsl --list --running --quiet 2>$null)
if ($LASTEXITCODE -eq 0) {
    $runningDistros = @(
        $rawRunningDistros |
            ForEach-Object { ($_ -replace "`0", "").Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
}
$otherDistros = @($runningDistros | Where-Object { $_ -notin @("docker-desktop", "docker-desktop-data") })
if ($otherDistros.Count -gt 0 -and -not $ForceWslShutdown) {
    Write-Host "[6/6] Skipping 'wsl --shutdown' because other WSL2 distros are running: $($otherDistros -join ', '). Pass -ForceWslShutdown to force." -ForegroundColor Yellow
} else {
    Write-Host "[6/6] Shutting down WSL2 (wsl --shutdown)..." -ForegroundColor Yellow
    wsl --shutdown
    Start-Sleep -Seconds 2
}

Write-Host ""
Write-Host "=== Idle state ===" -ForegroundColor Green
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    $vram = nvidia-smi --query-gpu=memory.used,memory.free,memory.total --format=csv,noheader
    Write-Host "GPU VRAM (used / free / total): $vram" -ForegroundColor Cyan
}
wsl --list --running
