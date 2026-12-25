param(
    [switch]$Silent,
    [int]$Port = 8085,
    [string]$ApiKey = ""
)

$ErrorActionPreference = 'Stop'
$baseDir   = $PSScriptRoot
$rootDir   = Split-Path -Parent $baseDir
$commonMod = Join-Path $rootDir "scripts\Common.psm1"
if (Test-Path -LiteralPath $commonMod) {
    Import-Module $commonMod -Force
}

$exePath   = Join-Path $baseDir "llama-server.exe"
$presetIni = Join-Path $baseDir "presets.ini"
$logDir    = Join-Path $baseDir "logs"

if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    if (-not [string]::IsNullOrWhiteSpace($env:LLAMA_API_KEY)) {
        $ApiKey = $env:LLAMA_API_KEY
    } elseif (-not [string]::IsNullOrWhiteSpace($env:LLAMA_SERVER_API_KEY)) {
        $ApiKey = $env:LLAMA_SERVER_API_KEY
    } elseif (Get-Command Resolve-AiStackPaths -ErrorAction SilentlyContinue) {
        $paths = Resolve-AiStackPaths -RootDir $rootDir
        $envMap = Read-DotEnvFile -EnvPath $paths.EnvFile
        if ($envMap.ContainsKey("LLAMA_SERVER_API_KEY")) {
            $ApiKey = $envMap["LLAMA_SERVER_API_KEY"]
        }
    }
}
if ([string]::IsNullOrWhiteSpace($ApiKey) -or $ApiKey -match '^(?:REPLACE_WITH_|CHANGE_ME)') {
    throw "LLAMA_SERVER_API_KEY is required (pass -ApiKey or set LLAMA_API_KEY / LLAMA_SERVER_API_KEY in .env)."
}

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
    if (-not $Silent) { Write-Host "[OK] llama-server is already running on port $Port" -ForegroundColor Green }
    return
}

# Pass API key via LLAMA_API_KEY environment variable so it never appears in process command lines.
$argsList = @(
    "--models-preset", $presetIni,
    "--models-max", "1",
    "--host", "0.0.0.0",
    "--port", "$Port"
)

$launchBlock = {
    Start-Process -FilePath $exePath `
        -ArgumentList $argsList `
        -WorkingDirectory $baseDir `
        -WindowStyle Minimized `
        -RedirectStandardOutput (Join-Path $logDir "llama-server.out.log") `
        -RedirectStandardError  (Join-Path $logDir "llama-server.err.log")
}

if (Get-Command Invoke-WithScopedEnv -ErrorAction SilentlyContinue) {
    Invoke-WithScopedEnv `
        -SetEnv @{ LLAMA_API_KEY = $ApiKey } `
        -RemoveEnv @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY") `
        -ScriptBlock $launchBlock
} else {
    $prev = $env:LLAMA_API_KEY
    try {
        $env:LLAMA_API_KEY = $ApiKey
        & $launchBlock
    } finally {
        $env:LLAMA_API_KEY = $prev
    }
}

$ready = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 500
    if (Test-LlamaReady $Port) { $ready = $true; break }
}

if ($ready) {
    Write-Host "      [OK] llama-server router ready (127.0.0.1:$Port, 0 MiB idle VRAM)" -ForegroundColor Green
} else {
    Write-Host "      [WARN] llama-server did not respond on port $Port yet (log: $logDir\llama-server.err.log)" -ForegroundColor Yellow
}
