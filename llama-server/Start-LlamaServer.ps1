param(
    [switch]$Silent,
    [int]$Port = 8085
)

$ErrorActionPreference = 'Stop'
$baseDir   = "D:\AI\llama-server"
$exePath   = Join-Path $baseDir "llama-server.exe"
$presetIni = Join-Path $baseDir "presets.ini"
$logDir    = Join-Path $baseDir "logs"

if (-not (Test-Path $exePath))   { throw "llama-server.exe not found at $exePath" }
if (-not (Test-Path $presetIni)) { throw "presets.ini not found at $presetIni" }
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Test-LlamaReady([int]$p) {
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$p/health" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
        return ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400)
    } catch { return $false }
}

if (Test-LlamaReady $Port) {
    if (-not $Silent) { Write-Host "[OK] llama-server laeuft bereits auf Port $Port" -ForegroundColor Green }
    return
}

$argsList = @(
    "--models-preset", $presetIni,
    "--models-max", "1",
    "--host", "0.0.0.0",
    "--port", "$Port",
    "--api-key", "local-llama-key"
)

Start-Process -FilePath $exePath `
    -ArgumentList $argsList `
    -WorkingDirectory $baseDir `
    -WindowStyle Minimized `
    -RedirectStandardOutput (Join-Path $logDir "llama-server.out.log") `
    -RedirectStandardError  (Join-Path $logDir "llama-server.err.log")

$ready = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 500
    if (Test-LlamaReady $Port) { $ready = $true; break }
}

if ($ready) {
    Write-Host "      [OK] llama-server Router bereit (127.0.0.1:$Port, 0 MiB Idle-VRAM)" -ForegroundColor Green
} else {
    Write-Host "      [WARN] llama-server antwortet noch nicht auf Port $Port (Log: $logDir\llama-server.err.log)" -ForegroundColor Yellow
}
