function Resolve-AiStackRoot {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptDir,

        [string]$ExplicitRoot = ""
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitRoot)) {
        return $ExplicitRoot
    }
    if (Test-Path (Join-Path $ScriptDir "docker\docker-compose.yml")) {
        return $ScriptDir
    }
    return (Split-Path -Parent $ScriptDir)
}

function Resolve-AiStackPaths {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir
    )
    $dockerDir = Join-Path $RootDir "docker"
    $comfyDir = if (Test-Path (Join-Path $RootDir "ComfyUI\main.py")) {
        Join-Path $RootDir "ComfyUI"
    } elseif (Test-Path (Join-Path $RootDir "ComfyUI-app\main.py")) {
        Join-Path $RootDir "ComfyUI-app"
    } elseif (Test-Path (Join-Path $RootDir "comfyui")) {
        Join-Path $RootDir "ComfyUI-app"
    } else {
        Join-Path $RootDir "comfyui"
    }
    return @{
        RootDir   = $RootDir
        DockerDir = $dockerDir
        ComfyDir  = $comfyDir
        LlamaDir  = Join-Path $RootDir "llama-server"
        EnvFile   = Join-Path $dockerDir ".env"
    }
}

function Read-DotEnvFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$EnvPath
    )
    $map = @{}
    if (-not (Test-Path -LiteralPath $EnvPath)) {
        return $map
    }
    foreach ($line in (Get-Content -LiteralPath $EnvPath -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) { continue }
        $eqIdx = $trimmed.IndexOf("=")
        if ($eqIdx -gt 0) {
            $k = $trimmed.Substring(0, $eqIdx).Trim()
            $rawVal = $trimmed.Substring($eqIdx + 1).Trim()
            if ($rawVal -match '^"([^"]*)"(?:\s+#.*)?$') {
                $v = $Matches[1]
            } elseif ($rawVal -match "^'([^']*)'(?:\s+#.*)?$") {
                $v = $Matches[1]
            } else {
                $v = ($rawVal -replace '\s+#.*$', '').Trim()
            }
            $map[$k] = $v
        }
    }
    return $map
}

function Assert-RequiredSecrets {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$EnvMap,

        [Parameter(Mandatory = $true)]
        [string[]]$Keys,

        [string]$EnvPath = ".env"
    )
    $resolved = @{}
    foreach ($reqKey in $Keys) {
        $val = if ($EnvMap.ContainsKey($reqKey)) {
            $EnvMap[$reqKey]
        } else {
            [Environment]::GetEnvironmentVariable($reqKey)
        }
        if ([string]::IsNullOrWhiteSpace($val) -or $val -match '^(?:REPLACE_WITH_|CHANGE_ME)') {
            throw "$reqKey is missing or still a placeholder in $EnvPath."
        }
        $resolved[$reqKey] = $val
    }
    return $resolved
}

function Invoke-WithScopedEnv {
    param(
        [hashtable]$SetEnv = @{},
        [string[]]$RemoveEnv = @(),
        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock
    )
    $allKeys = New-Object System.Collections.Generic.HashSet[string]
    foreach ($k in $SetEnv.Keys) { [void]$allKeys.Add($k) }
    foreach ($k in $RemoveEnv) { [void]$allKeys.Add($k) }

    $backup = @{}
    foreach ($k in $allKeys) {
        $backup[$k] = [Environment]::GetEnvironmentVariable($k, "Process")
    }
    try {
        foreach ($k in $RemoveEnv) {
            [Environment]::SetEnvironmentVariable($k, $null, "Process")
        }
        foreach ($k in $SetEnv.Keys) {
            [Environment]::SetEnvironmentVariable($k, [string]$SetEnv[$k], "Process")
        }
        & $ScriptBlock
    } finally {
        foreach ($k in $allKeys) {
            [Environment]::SetEnvironmentVariable($k, $backup[$k], "Process")
        }
    }
}

function Get-AiStackModules {
    param(
        [hashtable]$EnvMap = @{}
    )
    $defaultModules = @("core", "rag", "search", "heavy-llm", "voice", "media", "sandbox", "lan-https")
    $raw = if ($EnvMap -and $EnvMap.ContainsKey("AI_STACK_MODULES")) {
        [string]$EnvMap["AI_STACK_MODULES"]
    } else {
        [string][Environment]::GetEnvironmentVariable("AI_STACK_MODULES")
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $defaultModules
    }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($item in ($raw -split ',')) {
        $norm = $item.Trim().ToLowerInvariant()
        if ($norm -and -not $list.Contains($norm)) {
            $list.Add($norm)
        }
    }
    if (-not $list.Contains("core")) {
        $list.Insert(0, "core")
    }
    return $list.ToArray()
}

function Get-ComposeProfilesFromModules {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Modules
    )
    $profileModules = @("rag", "search", "voice", "sandbox", "lan-https")
    $active = New-Object System.Collections.Generic.List[string]
    foreach ($p in $profileModules) {
        if ($Modules -contains $p) {
            $active.Add($p)
        }
    }
    return $active.ToArray()
}

function Get-ComposeFileArgs {
    param(
        [Parameter(Mandatory = $true)]
        [string]$DockerDir,

        [Parameter(Mandatory = $true)]
        [string[]]$Modules,

        [bool]$LowRamMode = $false,

        [bool]$ForceLocalhost = $false,

        [bool]$BootstrapOnline = $false
    )
    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add("-f")
    $argsList.Add("docker-compose.yml")

    if ($ForceLocalhost -or ($Modules -notcontains "lan-https")) {
        $localFile = Join-Path $DockerDir "docker-compose.localhost.yml"
        if (Test-Path -LiteralPath $localFile) {
            $argsList.Add("-f")
            $argsList.Add("docker-compose.localhost.yml")
        }
    }
    if ($LowRamMode) {
        $lowRamFile = Join-Path $DockerDir "docker-compose.lowram.yml"
        if (Test-Path -LiteralPath $lowRamFile) {
            $argsList.Add("-f")
            $argsList.Add("docker-compose.lowram.yml")
        }
    }
    if ($BootstrapOnline) {
        $bootFile = Join-Path $DockerDir "docker-compose.bootstrap.yml"
        if (Test-Path -LiteralPath $bootFile) {
            $argsList.Add("-f")
            $argsList.Add("docker-compose.bootstrap.yml")
        }
    }
    return $argsList.ToArray()
}

function Test-AdminExists {
    param(
        [Parameter(Mandatory = $true)]
        [string]$DockerDir,

        [string]$DbPath = "",

        [scriptblock]$QueryScriptBlock = $null
    )
    $resolvedDb = if (-not [string]::IsNullOrWhiteSpace($DbPath)) { $DbPath } else { Join-Path $DockerDir "data\webui.db" }
    if (-not (Test-Path -LiteralPath $resolvedDb)) {
        return $false
    }
    if ($null -ne $QueryScriptBlock) {
        try {
            return ([int](& $QueryScriptBlock $resolvedDb) -ge 1)
        } catch {
            return $false
        }
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        return $false
    }
    $dataDir = Split-Path -Parent $resolvedDb
    $dbLeaf = Split-Path -Leaf $resolvedDb
    $image = "ghcr.io/open-webui/open-webui@sha256:e395a16445712837b23b3ac3a23b9c02040a06b0db9fb6a5b95e68893ee5ee6c"
    $pyCode = "import sqlite3; c=sqlite3.connect('file:/db/$dbLeaf?mode=ro', uri=True); print(c.execute(""SELECT COUNT(*) FROM user WHERE role='admin'"").fetchone()[0])"
    try {
        $out = & docker run --rm --network none -v "${dataDir}:/db:ro" $image python3 -c $pyCode 2>$null
        if ($LASTEXITCODE -ne 0) { return $false }
        $count = 0
        if ([int]::TryParse((($out -join "").Trim()), [ref]$count)) {
            return ($count -ge 1)
        }
    } catch {}
    return $false
}

function Resolve-EffectiveComposePlan {
    param(
        [Parameter(Mandatory = $true)]
        [string]$DockerDir,

        [Parameter(Mandatory = $true)]
        [string[]]$Modules,

        [string]$WebUiPort = "3000",

        [bool]$AdminExists = $false,

        [bool]$LowRamMode = $false,

        [bool]$BootstrapOnline = $false
    )
    $lanRequested = ($Modules -contains "lan-https")
    $activeProfiles = @(Get-ComposeProfilesFromModules -Modules $Modules)
    $effectiveLanHttps = $lanRequested
    $forceLocalhost = (-not $lanRequested)
    $corsOverride = $null
    $notice = ""

    if ($lanRequested -and (-not $AdminExists)) {
        $effectiveLanHttps = $false
        $forceLocalhost = $true
        $activeProfiles = @($activeProfiles | Where-Object { $_ -ne "lan-https" })
        $corsOverride = "http://localhost:${WebUiPort};http://127.0.0.1:${WebUiPort}"
        $notice = "LAN access stays off until you create the admin account at http://localhost:$WebUiPort"
    }

    $composeFileArgs = @(Get-ComposeFileArgs `
        -DockerDir $DockerDir `
        -Modules $Modules `
        -LowRamMode $LowRamMode `
        -ForceLocalhost $forceLocalhost `
        -BootstrapOnline $BootstrapOnline)

    return @{
        EffectiveLanHttps = $effectiveLanHttps
        ActiveProfiles    = $activeProfiles
        ComposeFileArgs   = $composeFileArgs
        CorsOverride      = $corsOverride
        Notice            = $notice
    }
}

function Write-Utf8NoBomLf {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $normalized = $Content -replace "`r`n", "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8NoBom)
}

function Get-InstallState {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir
    )
    $statePath = Join-Path $RootDir "install-state.json"
    if (-not (Test-Path -LiteralPath $statePath)) {
        return $null
    }
    try {
        return (Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Set-InstallState {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [Parameter(Mandatory = $true)]
        [string]$Stage,

        [hashtable]$Data = @{}
    )
    $statePath = Join-Path $RootDir "install-state.json"
    $state = [ordered]@{
        schema_version = 1
        updated_at     = (Get-Date -Format "o")
        stage          = $Stage
        data           = $Data
    }
    Write-Utf8NoBomLf -Path $statePath -Content (($state | ConvertTo-Json -Depth 6) + "`n")
}

function Split-CsvParam {
    param(
        [string[]]$Values = @(),
        [switch]$PreserveCase
    )
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($val in $Values) {
        if ([string]::IsNullOrWhiteSpace($val)) { continue }
        foreach ($part in ($val -split ',')) {
            $t = $part.Trim()
            if (-not $PreserveCase) { $t = $t.ToLowerInvariant() }
            if ($t -and -not $list.Contains($t)) {
                $list.Add($t)
            }
        }
    }
    return $list.ToArray()
}

function Update-SessionPath {
    $machinePath = try { [Environment]::GetEnvironmentVariable("Path", "Machine") } catch { "" }
    $userPath = try { [Environment]::GetEnvironmentVariable("Path", "User") } catch { "" }
    $sep = [System.IO.Path]::PathSeparator
    $parts = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $extraDirs = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $extraDirs.Add((Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links"))
        $extraDirs.Add((Join-Path $env:LOCALAPPDATA "Programs\Ollama"))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        $extraDirs.Add((Join-Path $env:ProgramFiles "Git\cmd"))
        $extraDirs.Add((Join-Path $env:ProgramFiles "Docker\Docker\resources\bin"))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $extraDirs.Add((Join-Path $env:USERPROFILE ".local\bin"))
    }
    foreach ($dir in $extraDirs) {
        if ($dir -and (Test-Path -LiteralPath $dir) -and $seen.Add($dir)) {
            $parts.Add($dir)
        }
    }
    foreach ($raw in @($machinePath, $userPath, $env:Path)) {
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        foreach ($entry in ($raw -split [regex]::Escape($sep))) {
            $trimmed = $entry.Trim()
            if ($trimmed -and $seen.Add($trimmed)) {
                $parts.Add($trimmed)
            }
        }
    }
    $env:Path = $parts -join $sep
}

function Get-Ipv4Cidr {
    param(
        [Parameter(Mandatory = $true)]
        [string]$IpAddress,

        [Parameter(Mandatory = $true)]
        [int]$PrefixLength
    )
    if ($PrefixLength -lt 0 -or $PrefixLength -gt 32) {
        throw "PrefixLength must be between 0 and 32 (got $PrefixLength)."
    }
    $ipBytes = ([System.Net.IPAddress]::Parse($IpAddress)).GetAddressBytes()
    if ($ipBytes.Length -ne 4) {
        throw "Expected IPv4 address: $IpAddress"
    }
    $maxIp = [uint64]4294967295
    $maskInt = if ($PrefixLength -eq 0) {
        [uint32]0
    } elseif ($PrefixLength -eq 32) {
        [uint32]$maxIp
    } else {
        [uint32](($maxIp -shl (32 - $PrefixLength)) -band $maxIp)
    }
    $maskBytes = [System.BitConverter]::GetBytes($maskInt)
    [Array]::Reverse($maskBytes)
    $netBytes = for ($i = 0; $i -lt 4; $i++) { $ipBytes[$i] -band $maskBytes[$i] }
    return "$(($netBytes -join '.'))/$PrefixLength"
}

function Test-IsOneDrivePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetPath
    )
    $od = [string]$env:OneDrive
    return ($TargetPath -match '(?i)(?:^|[\\/])OneDrive(?:\s*-\s*[^\\/]+)?(?:[\\/]|$)') -or (
        -not [string]::IsNullOrWhiteSpace($od) -and $TargetPath.StartsWith($od, [System.StringComparison]::OrdinalIgnoreCase)
    )
}

function Get-BlockedModuleNames {
    param(
        $BlockedObj
    )
    if ($null -eq $BlockedObj) { return @() }
    if ($BlockedObj -is [System.Collections.IDictionary]) { return @($BlockedObj.Keys) }
    if ($BlockedObj -is [System.Array]) { return @($BlockedObj) }
    return @($BlockedObj.PSObject.Properties.Name)
}

function Get-StoredBackendBind {
    param(
        [string]$RootDir = ""
    )
    if (-not [string]::IsNullOrWhiteSpace($RootDir)) {
        $cfgPath = Join-Path $RootDir "stack.config.json"
        if (Test-Path -LiteralPath $cfgPath) {
            try {
                $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($cfg.PSObject.Properties["backend_bind"] -and -not [string]::IsNullOrWhiteSpace([string]$cfg.backend_bind)) {
                    $val = ([string]$cfg.backend_bind).Trim()
                    if ($val -in @("127.0.0.1", "0.0.0.0")) {
                        return $val
                    }
                }
            } catch {}
        }
    }
    return "127.0.0.1"
}

function Set-ComfyListenFlag {
    param(
        [string]$Flags = "",
        [string]$BindAddress = "127.0.0.1"
    )
    $trimmed = if ($null -eq $Flags) { "" } else { $Flags.Trim() }
    if ($trimmed -match '(?i)(?:^|\s)--listen\s+\S+') {
        return ([regex]::Replace($trimmed, '(?i)(^|\s)--listen\s+\S+', "`$1--listen $BindAddress")).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return "--listen $BindAddress"
    }
    return "--listen $BindAddress $trimmed"
}

function Test-BackendFirewallRules {
    param(
        [scriptblock]$CheckRulesScriptBlock = $null
    )
    if ($null -ne $CheckRulesScriptBlock) {
        return [bool](& $CheckRulesScriptBlock)
    }
    $rules = @(Get-NetFirewallRule -DisplayName 'AI-Stack:*' -ErrorAction SilentlyContinue | Where-Object {
        $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' -and $_.Enabled -eq 'True'
    })
    if ($rules.Count -eq 0) {
        return $false
    }
    foreach ($port in @('11434', '8188', '8085')) {
        $matched = $false
        foreach ($r in $rules) {
            if ($r.DisplayName -like "*$port*") {
                $matched = $true
                break
            }
            $pf = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $r -ErrorAction SilentlyContinue
            if ($pf -and ($pf.LocalPort -contains $port)) {
                $matched = $true
                break
            }
        }
        if (-not $matched) {
            return $false
        }
    }
    return $true
}

function Test-DockerLoopbackReachable {
    param(
        [string]$CaddyImage = "caddy@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0",
        [scriptblock]$ProbeScriptBlock = $null
    )
    if ($null -ne $ProbeScriptBlock) {
        return [bool](& $ProbeScriptBlock)
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        return $false
    }
    $listener = $null
    $rs = $null
    $ps = $null
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port

        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript({
            param($tcpListener)
            try {
                $deadline = [DateTime]::UtcNow.AddSeconds(6)
                while ([DateTime]::UtcNow -lt $deadline) {
                    if ($tcpListener.Pending()) {
                        $client = $tcpListener.AcceptTcpClient()
                        try {
                            $stream = $client.GetStream()
                            $buf = New-Object byte[] 1024
                            if ($stream.DataAvailable) { [void]$stream.Read($buf, 0, $buf.Length) }
                            $resp = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`nOK")
                            $stream.Write($resp, 0, $resp.Length)
                            $stream.Flush()
                        } finally {
                            $client.Close()
                        }
                        break
                    }
                    Start-Sleep -Milliseconds 50
                }
            } catch {}
        }).AddArgument($listener)
        $async = $ps.BeginInvoke()

        $out = & docker run --rm --add-host=host.docker.internal:host-gateway $CaddyImage wget -qO- -T 3 "http://host.docker.internal:$port" 2>$null
        $ok = ($LASTEXITCODE -eq 0) -and (($out -join "").Trim() -eq "OK")
        try { $ps.EndInvoke($async) | Out-Null } catch {}
        return $ok
    } catch {
        return $false
    } finally {
        if ($null -ne $listener) { try { $listener.Stop() } catch {} }
        if ($null -ne $ps) { try { $ps.Dispose() } catch {} }
        if ($null -ne $rs) { try { $rs.Close(); $rs.Dispose() } catch {} }
    }
}

function Get-BackendBindAddress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [switch]$SkipFirewall,

        [switch]$AcceptUnprotectedBackends,

        [scriptblock]$ProbeScriptBlock = $null,

        [scriptblock]$CheckRulesScriptBlock = $null
    )
    $loopbackOk = Test-DockerLoopbackReachable -ProbeScriptBlock $ProbeScriptBlock
    $bind = "127.0.0.1"
    if ($loopbackOk) {
        $bind = "127.0.0.1"
    } elseif ($SkipFirewall -and (-not $AcceptUnprotectedBackends)) {
        Write-Host "[WARN] Docker loopback probe failed, but -SkipFirewall is set without -AcceptUnprotectedBackends; keeping backend_bind=127.0.0.1." -ForegroundColor Yellow
        $bind = "127.0.0.1"
    } else {
        if (-not $AcceptUnprotectedBackends) {
            $fwOk = Test-BackendFirewallRules -CheckRulesScriptBlock $CheckRulesScriptBlock
            if (-not $fwOk) {
                throw "Refusing to bind backends (Ollama 11434, ComfyUI 8188, llama-server 8085) to 0.0.0.0 because AI-Stack:* Windows Firewall block rules for ports 11434, 8188, and 8085 are not present. Run scripts\harden_firewall.ps1 as Administrator first (or pass -AcceptUnprotectedBackends to override)."
            }
        }
        $bind = "0.0.0.0"
    }

    $cfgPath = Join-Path $RootDir "stack.config.json"
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $cfg | Add-Member -NotePropertyName "backend_bind" -NotePropertyValue $bind -Force
            if ($cfg.PSObject.Properties["comfyui_flags"] -and -not [string]::IsNullOrWhiteSpace([string]$cfg.comfyui_flags)) {
                $cfg.comfyui_flags = Set-ComfyListenFlag -Flags ([string]$cfg.comfyui_flags) -BindAddress $bind
            }
            Write-Utf8NoBomLf -Path $cfgPath -Content (($cfg | ConvertTo-Json -Depth 6) + "`n")
        } catch {}
    }
    $paths = Resolve-AiStackPaths -RootDir $RootDir
    if (Test-Path -LiteralPath $paths.EnvFile) {
        try {
            $rawEnv = Get-Content -LiteralPath $paths.EnvFile -Raw -Encoding UTF8
            if ($rawEnv -match '(?m)^COMFYUI_FLAGS=(.+)$') {
                $updatedFlags = Set-ComfyListenFlag -Flags $Matches[1].Trim() -BindAddress $bind
                $rawEnv = [regex]::Replace($rawEnv, '(?m)^COMFYUI_FLAGS=.*$', "COMFYUI_FLAGS=$updatedFlags")
                Write-Utf8NoBomLf -Path $paths.EnvFile -Content $rawEnv
            }
        } catch {}
    }
    return $bind
}

function Set-OllamaHostConfig {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [string]$BindAddress = "",

        [int]$OllamaContextLength = 16384,

        [int]$OllamaMaxLoadedModels = 2,

        [switch]$ForceMoveOllamaModels,

        [switch]$DryRun,

        [switch]$SkipRestart,

        [scriptblock]$EnvSetterScriptBlock = $null
    )
    if ([string]::IsNullOrWhiteSpace($BindAddress)) {
        $BindAddress = Get-StoredBackendBind -RootDir $RootDir
    }
    $existingModelsEnv = [Environment]::GetEnvironmentVariable("OLLAMA_MODELS", "User")
    $defaultUserOllamaModels = Join-Path $env:USERPROFILE ".ollama\models"
    $defaultManifestsDir = Join-Path $defaultUserOllamaModels "manifests"
    $hasDefaultModels = (Test-Path -LiteralPath $defaultManifestsDir) -and (@(Get-ChildItem -LiteralPath $defaultManifestsDir -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0)

    $targetModelsDir = if (-not $ForceMoveOllamaModels -and -not [string]::IsNullOrWhiteSpace($existingModelsEnv) -and (Test-Path -LiteralPath $existingModelsEnv)) {
        $existingModelsEnv
    } elseif (-not $ForceMoveOllamaModels -and $hasDefaultModels) {
        Write-Host "[INFO] Preserving existing Ollama models in $defaultUserOllamaModels (pass -ForceMoveOllamaModels to relocate)." -ForegroundColor DarkCyan
        $defaultUserOllamaModels
    } else {
        Join-Path $RootDir "ollama\models"
    }

    $ollamaVars = [ordered]@{
        OLLAMA_HOST              = "${BindAddress}:11434"
        OLLAMA_MODELS            = $targetModelsDir
        OLLAMA_FLASH_ATTENTION   = "1"
        OLLAMA_KV_CACHE_TYPE     = "q8_0"
        OLLAMA_GPU_OVERHEAD      = "268435456"
        OLLAMA_CONTEXT_LENGTH    = "$OllamaContextLength"
        OLLAMA_MAX_LOADED_MODELS = "$OllamaMaxLoadedModels"
        OLLAMA_NUM_PARALLEL      = "1"
        OLLAMA_KEEP_ALIVE        = "15m"
        OLLAMA_NOHISTORY         = "1"
    }

    if ($DryRun) {
        Write-Host "[DRY-RUN] Would set OLLAMA_* User env vars (OLLAMA_HOST=${BindAddress}:11434, OLLAMA_MODELS=$targetModelsDir, CTX=$OllamaContextLength, MAX_LOADED=$OllamaMaxLoadedModels)" -ForegroundColor DarkCyan
        return $ollamaVars
    }

    # Back up original OLLAMA_* User env vars once before the first change (for clean restore on uninstall)
    $backupPath = Join-Path $RootDir "state\ollama-env-backup.json"
    if (-not (Test-Path -LiteralPath $backupPath)) {
        $origMap = [ordered]@{}
        foreach ($k in $ollamaVars.Keys) {
            $curVal = [Environment]::GetEnvironmentVariable($k, "User")
            $origMap[$k] = [ordered]@{
                was_set = ($null -ne $curVal)
                value   = $curVal
            }
        }
        $backupObj = [ordered]@{
            schema_version = 1
            created_at     = (Get-Date -Format "o")
            vars           = $origMap
        }
        Write-Utf8NoBomLf -Path $backupPath -Content (($backupObj | ConvertTo-Json -Depth 5) + "`n")
    }

    foreach ($k in $ollamaVars.Keys) {
        if ($null -ne $EnvSetterScriptBlock) {
            & $EnvSetterScriptBlock $k $ollamaVars[$k]
        } else {
            [Environment]::SetEnvironmentVariable($k, $ollamaVars[$k], "User")
        }
    }
    Write-Host "[OK] Configured OLLAMA_* User env vars (OLLAMA_HOST=${BindAddress}:11434, OLLAMA_MODELS=$targetModelsDir)" -ForegroundColor Green

    if (-not $SkipRestart) {
        $ollamaUp = Start-OllamaHost -RootDir $RootDir -BindAddress $BindAddress -ExtraEnv $ollamaVars -TimeoutSeconds 30 -Restart
        if ($ollamaUp) {
            Write-Host "[OK] Ollama restarted with updated env (${BindAddress}:11434, models=$targetModelsDir)" -ForegroundColor Green
        } else {
            Write-Host "[WARN] Ollama did not respond on 127.0.0.1:11434 within 30s; Start-AI-Stack.ps1 will retry." -ForegroundColor Yellow
        }
    }
    return $ollamaVars
}

function Start-OllamaHost {
    param(
        [string]$RootDir = "",
        [string]$BindAddress = "",
        [hashtable]$ExtraEnv = @{},
        [int]$TimeoutSeconds = 30,
        [switch]$Restart
    )
    if ($Restart) {
        Get-Process -Name "ollama", "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }
    $ollamaKeys = @(
        "OLLAMA_HOST", "OLLAMA_MODELS", "OLLAMA_FLASH_ATTENTION", "OLLAMA_KV_CACHE_TYPE",
        "OLLAMA_GPU_OVERHEAD", "OLLAMA_CONTEXT_LENGTH", "OLLAMA_MAX_LOADED_MODELS",
        "OLLAMA_NUM_PARALLEL", "OLLAMA_KEEP_ALIVE", "OLLAMA_NOHISTORY"
    )
    $launchEnv = @{}
    foreach ($uk in $ollamaKeys) {
        $uv = [Environment]::GetEnvironmentVariable($uk, "User")
        if (-not [string]::IsNullOrWhiteSpace($uv)) {
            $launchEnv[$uk] = $uv
        }
    }
    if ($ExtraEnv) {
        foreach ($ek in $ExtraEnv.Keys) {
            $launchEnv[$ek] = [string]$ExtraEnv[$ek]
        }
    }
    if (-not $launchEnv.ContainsKey("OLLAMA_HOST") -or [string]::IsNullOrWhiteSpace($launchEnv["OLLAMA_HOST"])) {
        $resolvedBind = if (-not [string]::IsNullOrWhiteSpace($BindAddress)) { $BindAddress } else { Get-StoredBackendBind -RootDir $RootDir }
        $launchEnv["OLLAMA_HOST"] = "${resolvedBind}:11434"
    }
    $ollamaApp = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama app.exe"
    } else {
        ""
    }
    Invoke-WithScopedEnv -SetEnv $launchEnv -RemoveEnv @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY", "LLAMA_API_KEY") -ScriptBlock {
        if ($ollamaApp -and (Test-Path -LiteralPath $ollamaApp)) {
            Start-Process -FilePath $ollamaApp -WindowStyle Minimized
        } elseif (Get-Command ollama -ErrorAction SilentlyContinue) {
            Start-Process -FilePath "ollama" -ArgumentList "serve" -WindowStyle Hidden
        }
    }
    for ($i = 0; $i -lt $TimeoutSeconds; $i++) {
        Start-Sleep -Seconds 1
        try {
            $r = Invoke-WebRequest -Uri "http://127.0.0.1:11434/api/version" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
            if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400) {
                return $true
            }
        } catch {}
    }
    return $false
}

function Get-DesktopPath {
    $desktop = [Environment]::GetFolderPath("Desktop")
    if ([string]::IsNullOrWhiteSpace($desktop) -and -not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $fallback = Join-Path $env:USERPROFILE "Desktop"
        $exists = try { Test-Path -LiteralPath $fallback -ErrorAction Stop } catch { $false }
        if ($exists) { $desktop = $fallback }
    }
    return $desktop
}

function Stop-ComfyUiProcess {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComfyDir
    )
    $pids = New-Object System.Collections.Generic.HashSet[int]
    $pidFile = Join-Path $ComfyDir "comfyui.pid"
    if (Test-Path -LiteralPath $pidFile) {
        $rawPid = "$(Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue)".Trim()
        $parsedPid = 0
        if ([int]::TryParse($rawPid, [ref]$parsedPid) -and $parsedPid -gt 0) {
            $proc = Get-Process -Id $parsedPid -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -like 'python*') {
                [void]$pids.Add($parsedPid)
            }
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }
    Get-NetTCPConnection -LocalPort 8188 -State Listen -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.OwningProcess -gt 0) {
            $proc = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -like 'python*') {
                [void]$pids.Add([int]$_.OwningProcess)
            }
        }
    }
    Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue | Where-Object {
        $_.CommandLine -match 'main\.py.*--port\s+8188'
    } | ForEach-Object {
        [void]$pids.Add([int]$_.ProcessId)
    }
    foreach ($targetPid in $pids) {
        Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue
    }
    return @($pids)
}

function Get-MemoryBudget {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Modules,

        [int]$WslMemoryGb = 8,

        [int]$SwapGb = 4,

        [bool]$LowRamMode = $false
    )
    $caps = [ordered]@{
        "open-webui" = $(if ($LowRamMode) { 1536 } else { 2816 })
    }
    if ($Modules -contains "rag") {
        $caps["docling"] = $(if ($LowRamMode) { 1280 } else { 2048 })
    }
    if ($Modules -contains "search") {
        $caps["searxng"] = 384
    }
    if ($Modules -contains "voice") {
        $caps["speaches"] = $(if ($LowRamMode) { 768 } else { 1536 })
        $caps["tts-router"] = $(if ($LowRamMode) { 512 } else { 896 })
    }
    if ($Modules -contains "sandbox") {
        $caps["jupyter"] = $(if ($LowRamMode) { 512 } else { 1024 })
        $caps["mcp-web"] = 192
        $caps["mcp-workspace"] = 192
    }
    if ($Modules -contains "lan-https") {
        $caps["caddy"] = 192
    }

    $sumMiB = 0
    foreach ($v in $caps.Values) { $sumMiB += [int]$v }
    $vmMiB = [math]::Max(1, $WslMemoryGb) * 1024
    $swapMiB = [math]::Max(0, $SwapGb) * 1024
    $vmPlusSwapMiB = $vmMiB + $swapMiB
    $exceedsVm = ($sumMiB -gt $vmMiB)
    $exceedsVmPlusSwap = ($sumMiB -gt $vmPlusSwapMiB)
    $status = if ($exceedsVmPlusSwap) { "block" } elseif ($exceedsVm) { "warn" } else { "ok" }
    $sumGiB = [math]::Round($sumMiB / 1024.0, 2)
    $msg = "Sum of per-container memory limits: ${sumMiB} MiB (${sumGiB} GiB) vs WSL2 VM ${WslMemoryGb} GB + ${SwapGb} GB swap ($status)"

    return [ordered]@{
        enabled_containers   = $caps
        sum_limits_mib       = $sumMiB
        sum_limits_gib       = $sumGiB
        wsl_memory_mib       = $vmMiB
        wsl_swap_mib         = $swapMiB
        exceeds_vm           = $exceedsVm
        exceeds_vm_plus_swap = $exceedsVmPlusSwap
        status               = $status
        message              = $msg
    }
}

function Get-FirewallExePatterns {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallRoot
    )
    $cleanRoot = $InstallRoot.TrimEnd('\', '/')
    return @(
        '*ollama*.exe',
        "$cleanRoot\*"
    )
}

function Invoke-FirewallRuleSync {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallRoot,

        [Parameter(Mandatory = $true)]
        [array]$RuleSpecs,

        [Parameter(Mandatory = $true)]
        [scriptblock]$GetRulesFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$GetAppFilterFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$DisableRuleFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$NewRuleFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$RemoveRuleFn,

        [string]$DisabledRecordPath = ""
    )
    $patterns = @(Get-FirewallExePatterns -InstallRoot $InstallRoot)
    if ([string]::IsNullOrWhiteSpace($DisabledRecordPath)) {
        $DisabledRecordPath = Join-Path $InstallRoot "state\disabled-firewall-rules.json"
    }

    # 1. Create ALL new rules first; roll back only newly created rules if any fails.
    $oldRules = @(& $GetRulesFn | Where-Object {
        $_.DisplayName -like 'AI-Stack:*' -or $_.DisplayName -like 'KI-Setup:*'
    })
    $createdNames = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($spec in $RuleSpecs) {
            $created = & $NewRuleFn $spec
            if ($created -and $created.Name) {
                $createdNames.Add([string]$created.Name)
            }
        }
    } catch {
        foreach ($cn in $createdNames) {
            try { & $RemoveRuleFn $cn } catch {}
        }
        throw "Failed to create firewall rule ($($_.Exception.Message)); rolled back $($createdNames.Count) new rule(s) and preserved existing rules."
    }

    # 2. Only AFTER all new rules succeed, remove old AI-Stack:* / legacy KI-Setup:* rules.
    foreach ($old in $oldRules) {
        if ($old -and $old.Name -and ($createdNames -notcontains [string]$old.Name)) {
            & $RemoveRuleFn ([string]$old.Name)
        }
    }

    # 3. Disable overly broad existing Allow rules ONLY for Ollama and executables inside this install root.
    $recordedDisabled = New-Object System.Collections.Generic.List[object]
    $seenRuleNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $DisabledRecordPath) {
        try {
            $prevRecs = Get-Content -LiteralPath $DisabledRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($r in @($prevRecs.rules)) {
                if ($r -and $r.name -and $seenRuleNames.Add([string]$r.name)) {
                    $recordedDisabled.Add($r)
                }
            }
        } catch {}
    }

    $openAllowRules = @(& $GetRulesFn | Where-Object {
        $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and [string]$_.Enabled -eq 'True' -and
        $_.DisplayName -notlike 'AI-Stack:*' -and $_.DisplayName -notlike 'KI-Setup:*'
    })
    foreach ($rule in $openAllowRules) {
        $prog = [string](& $GetAppFilterFn $rule)
        if ($prog -and ($patterns | Where-Object { $prog -like $_ })) {
            & $DisableRuleFn ([string]$rule.Name)
            if ($seenRuleNames.Add([string]$rule.Name)) {
                $recordedDisabled.Add([ordered]@{
                    name         = [string]$rule.Name
                    display_name = [string]$rule.DisplayName
                    program      = $prog
                    disabled_at  = (Get-Date -Format "o")
                })
            }
        }
    }
    if ($recordedDisabled.Count -gt 0) {
        $recObj = [ordered]@{
            schema_version = 1
            updated_at     = (Get-Date -Format "o")
            rules          = $recordedDisabled.ToArray()
        }
        Write-Utf8NoBomLf -Path $DisabledRecordPath -Content (($recObj | ConvertTo-Json -Depth 5) + "`n")
    }
    return @{
        CreatedCount = $createdNames.Count
        RemovedOld   = $oldRules.Count
        DisabledAll  = $recordedDisabled.Count
    }
}

function Find-LocalPythonExe {
    param([string]$RootDir = "")
    if (-not [string]::IsNullOrWhiteSpace($RootDir)) {
        $venvPy = Join-Path $RootDir ".venv\Scripts\python.exe"
        if (Test-Path -LiteralPath $venvPy) { return $venvPy }
    }
    foreach ($name in @("python", "python3")) {
        foreach ($cmd in @(Get-Command $name -All -ErrorAction SilentlyContinue)) {
            if ($cmd.Source -and ($cmd.Source -notlike "*\WindowsApps\*") -and (Test-Path -LiteralPath $cmd.Source)) {
                return $cmd.Source
            }
        }
    }
    if (Get-Command uv -ErrorAction SilentlyContinue) {
        $uvPy = ((& uv python find 2>$null) -join "").Trim()
        if ($uvPy -and (Test-Path -LiteralPath $uvPy)) { return $uvPy }
    }
    return ""
}

function Backup-StackState {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [int]$KeepCount = 5,

        [string]$DbPath = "",

        [string]$PythonExe = "",

        [string]$Timestamp = ""
    )
    $paths = Resolve-AiStackPaths -RootDir $RootDir
    $backupsRoot = Join-Path $RootDir "backups"
    if (-not (Test-Path -LiteralPath $backupsRoot)) {
        New-Item -ItemType Directory -Path $backupsRoot -Force | Out-Null
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERNAME)) {
        try {
            & icacls $backupsRoot /inheritance:r /grant:r "${env:USERNAME}:(OI)(CI)F" "SYSTEM:(OI)(CI)F" *> $null
        } catch {}
    }

    $ts = if (-not [string]::IsNullOrWhiteSpace($Timestamp)) { $Timestamp } else { (Get-Date -Format "yyyyMMdd-HHmmss") }
    $destDir = Join-Path $backupsRoot $ts
    $suffix = 1
    while (Test-Path -LiteralPath $destDir) {
        $destDir = Join-Path $backupsRoot "$ts-$suffix"
        $suffix++
    }
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null

    $copyPairs = @(
        @{ Src = $paths.EnvFile;                                          Dst = (Join-Path $destDir ".env") },
        @{ Src = (Join-Path $RootDir "stack.config.json");                Dst = (Join-Path $destDir "stack.config.json") },
        @{ Src = (Join-Path $paths.LlamaDir "presets.ini");               Dst = (Join-Path $destDir "presets.ini") },
        @{ Src = (Join-Path $paths.DockerDir "Caddyfile");                Dst = (Join-Path $destDir "Caddyfile") },
        @{ Src = (Join-Path $paths.DockerDir "searxng\settings.yml");     Dst = (Join-Path $destDir "settings.yml") }
    )
    $copiedFiles = New-Object System.Collections.Generic.List[string]
    foreach ($pair in $copyPairs) {
        if (Test-Path -LiteralPath $pair.Src) {
            Copy-Item -LiteralPath $pair.Src -Destination $pair.Dst -Force
            $copiedFiles.Add((Split-Path -Leaf $pair.Dst))
        }
    }

    # Back up webui.db using SQLite's online backup API (never a plain file copy).
    $useExplicitDb = -not [string]::IsNullOrWhiteSpace($DbPath)
    $resolvedDb = if ($useExplicitDb) { $DbPath } else { Join-Path $paths.DockerDir "data\webui.db" }
    $dbBackedUp = $false
    if (Test-Path -LiteralPath $resolvedDb) {
        $dbDst = Join-Path $destDir "webui.db"
        $containerRunning = $false
        if (-not $useExplicitDb -and (Get-Command docker -ErrorAction SilentlyContinue)) {
            $st = & docker inspect -f "{{.State.Status}}" open-webui 2>$null
            if ($LASTEXITCODE -eq 0 -and "$st".Trim() -eq "running") { $containerRunning = $true }
        }
        if ($containerRunning) {
            $tmpContainerDst = "/app/backend/data/.backup_tmp.db"
            $pyBackup = "import sqlite3; s=sqlite3.connect('/app/backend/data/webui.db', timeout=30); d=sqlite3.connect('$tmpContainerDst'); s.backup(d); d.close(); s.close()"
            & docker exec open-webui python3 -c $pyBackup *> $null
            if ($LASTEXITCODE -ne 0) {
                throw "Online SQLite backup inside open-webui container failed (exit $LASTEXITCODE)."
            }
            $tmpHost = Join-Path $paths.DockerDir "data\.backup_tmp.db"
            Move-Item -LiteralPath $tmpHost -Destination $dbDst -Force
            $dbBackedUp = $true
        } else {
            $py = if (-not [string]::IsNullOrWhiteSpace($PythonExe)) { $PythonExe } else { Find-LocalPythonExe -RootDir $RootDir }
            if ([string]::IsNullOrWhiteSpace($py)) {
                throw "Cannot perform online SQLite backup of '$resolvedDb': no local Python executable found and open-webui container is not running."
            }
            $pyCode = "import sqlite3, sys; s=sqlite3.connect(sys.argv[1], timeout=30); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()"
            & $py -c $pyCode $resolvedDb $dbDst
            if ($LASTEXITCODE -ne 0) {
                throw "Online SQLite backup of '$resolvedDb' failed (exit $LASTEXITCODE)."
            }
            $dbBackedUp = $true
        }
        $copiedFiles.Add("webui.db")
    }

    # Retain only the newest $KeepCount backup directories.
    if ($KeepCount -gt 0) {
        $allDirs = @(Get-ChildItem -LiteralPath $backupsRoot -Directory | Sort-Object Name -Descending)
        if ($allDirs.Count -gt $KeepCount) {
            foreach ($old in $allDirs[$KeepCount..($allDirs.Count - 1)]) {
                Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    return [ordered]@{
        backup_dir   = $destDir
        files        = $copiedFiles.ToArray()
        db_backed_up = $dbBackedUp
    }
}

function Write-ManagedConfigFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Content,

        [string]$VersionTag = "1.5.0"
    )
    $statePath = Join-Path $RootDir "state\generated-files.json"
    $hashes = [ordered]@{}
    if (Test-Path -LiteralPath $statePath) {
        try {
            $prev = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($prev -and $prev.PSObject.Properties["files"] -and $prev.files) {
                foreach ($p in $prev.files.PSObject.Properties) {
                    $hashes[$p.Name] = [string]$p.Value
                }
            }
        } catch {}
    }

    $normKey = (Resolve-Path -LiteralPath (Split-Path -Parent $Path) -ErrorAction SilentlyContinue)
    $relKey = if ($normKey) {
        $fullPath = Join-Path $normKey.Path (Split-Path -Leaf $Path)
        $rootFull = [System.IO.Path]::GetFullPath($RootDir).TrimEnd('\', '/') + "\"
        if ($fullPath.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            $fullPath.Substring($rootFull.Length).Replace('\', '/')
        } else {
            $fullPath.Replace('\', '/')
        }
    } else {
        $Path.Replace('\', '/')
    }

    $normNew = ($Content -replace "`r`n", "`n").TrimEnd("`n") + "`n"
    $newBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($normNew)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $newHash = ([BitConverter]::ToString($sha.ComputeHash($newBytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }

    $action = "written"
    if (Test-Path -LiteralPath $Path) {
        $curHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hashes.Contains($relKey)) {
            if ($curHash -eq $hashes[$relKey]) {
                Write-Utf8NoBomLf -Path $Path -Content $normNew
                $hashes[$relKey] = $newHash
                $action = "regenerated"
            } elseif ($curHash -eq $newHash) {
                $hashes[$relKey] = $newHash
                $action = "unchanged"
            } else {
                $newPath = "$Path.new"
                Write-Utf8NoBomLf -Path $newPath -Content $normNew
                Write-Host "[KEEP] User edited '$Path'; kept your version and wrote updated template to '$newPath'." -ForegroundColor Yellow
                $action = "kept_user_edit"
            }
        } elseif ($curHash -ne $newHash) {
            $bakPath = "$Path.before-$VersionTag"
            if (-not (Test-Path -LiteralPath $bakPath)) {
                Copy-Item -LiteralPath $Path -Destination $bakPath -Force
            }
            Write-Utf8NoBomLf -Path $Path -Content $normNew
            $hashes[$relKey] = $newHash
            Write-Host "[UPGRADE] Saved previous '$Path' to '$bakPath' before writing the $VersionTag version." -ForegroundColor Cyan
            $action = "backed_up_and_written"
        } else {
            $hashes[$relKey] = $newHash
            $action = "recorded"
        }
    } else {
        Write-Utf8NoBomLf -Path $Path -Content $normNew
        $hashes[$relKey] = $newHash
        $action = "created"
    }

    $stateObj = [ordered]@{
        schema_version = 1
        updated_at     = (Get-Date -Format "o")
        files          = $hashes
    }
    Write-Utf8NoBomLf -Path $statePath -Content (($stateObj | ConvertTo-Json -Depth 4) + "`n")
    return $action
}

function Get-BuildContextHash {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ContextDir
    )
    if (-not (Test-Path -LiteralPath $ContextDir)) {
        return ""
    }
    $rootFull = [System.IO.Path]::GetFullPath($ContextDir).TrimEnd('\', '/') + "\"
    $files = @(Get-ChildItem -LiteralPath $ContextDir -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -eq "Dockerfile" -or $_.Extension -eq ".py" -or $_.Name -like "requirements*"
    } | Sort-Object Name)
    if ($files.Count -eq 0) {
        return ""
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($f in $files) {
        $fh = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $rel = $f.FullName.Substring($rootFull.Length).Replace('\', '/')
        [void]$sb.AppendLine("$rel`:$fh")
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($sb.ToString())
        return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-RepoStackVersion {
    param(
        [string]$RootDir = ""
    )
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($RootDir)) {
        $candidates += (Join-Path $RootDir "pyproject.toml")
    }
    $repoFromMod = Split-Path -Parent $PSScriptRoot
    if ($repoFromMod) { $candidates += (Join-Path $repoFromMod "pyproject.toml") }
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($raw -match '(?m)^version\s*=\s*"([^"]+)"') {
                return $Matches[1].Trim()
            }
        }
    }
    return "0.0.0"
}

function Sync-PinnedGitRepo {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoDir,

        [Parameter(Mandatory = $true)]
        [string]$TargetCommit,

        [switch]$NoFetch
    )
    if (-not (Test-Path -LiteralPath (Join-Path $RepoDir ".git"))) {
        return @{ Updated = $false; SkippedDirty = $false; Missing = $true; Head = "" }
    }
    $head = ((& git -C $RepoDir rev-parse HEAD 2>$null) -join "").Trim()
    if ($LASTEXITCODE -ne 0) {
        return @{ Updated = $false; SkippedDirty = $false; Missing = $false; Head = ""; Error = "rev-parse failed" }
    }
    if ($head -ieq $TargetCommit) {
        return @{ Updated = $false; SkippedDirty = $false; Missing = $false; Head = $head }
    }
    $dirty = ((& git -C $RepoDir status --porcelain 2>$null) -join "`n").Trim()
    if (-not [string]::IsNullOrWhiteSpace($dirty)) {
        Write-Host "[SKIP] Local changes detected in '$RepoDir'; leaving at $head instead of updating to $TargetCommit." -ForegroundColor Yellow
        return @{ Updated = $false; SkippedDirty = $true; Missing = $false; Head = $head }
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        if (-not $NoFetch) {
            & git -C $RepoDir fetch --all --tags 2>$null | Out-Null
        }
        & git -C $RepoDir checkout $TargetCommit 2>$null | Out-Null
        $coExit = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($coExit -ne 0) {
        throw "git checkout '$TargetCommit' failed in '$RepoDir' (exit $coExit)."
    }
    $newHead = ((& git -C $RepoDir rev-parse HEAD 2>$null) -join "").Trim()
    return @{ Updated = $true; SkippedDirty = $false; Missing = $false; Head = $newHead }
}

function Update-PinnedLlamaServer {
    param(
        [Parameter(Mandatory = $true)]
        [string]$LlamaDir,

        [Parameter(Mandatory = $true)]
        [string]$StagingDir,

        [Parameter(Mandatory = $true)]
        [scriptblock]$HealthCheckFn,

        [scriptblock]$StopProcessFn = $null
    )
    $newExe = Join-Path $StagingDir "llama-server.exe"
    if (-not (Test-Path -LiteralPath $newExe)) {
        throw "Staging dir '$StagingDir' does not contain llama-server.exe."
    }
    $prevDir = "$LlamaDir.prev"
    if (Test-Path -LiteralPath $prevDir) {
        Remove-Item -LiteralPath $prevDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($null -ne $StopProcessFn) {
        & $StopProcessFn
    }

    # Swap current binaries into .prev, preserve non-binary user files (presets.ini, Start-LlamaServer.ps1).
    New-Item -ItemType Directory -Path $prevDir -Force | Out-Null
    $swappedOut = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $LlamaDir) {
        Get-ChildItem -LiteralPath $LlamaDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @(".exe", ".dll") } |
            ForEach-Object {
                Move-Item -LiteralPath $_.FullName -Destination (Join-Path $prevDir $_.Name) -Force
                $swappedOut.Add($_.Name)
            }
    } else {
        New-Item -ItemType Directory -Path $LlamaDir -Force | Out-Null
    }

    $installed = New-Object System.Collections.Generic.List[string]
    Get-ChildItem -LiteralPath $StagingDir -File -ErrorAction SilentlyContinue | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $LlamaDir $_.Name) -Force
        $installed.Add($_.Name)
    }

    $healthy = $false
    try {
        $healthy = [bool](& $HealthCheckFn)
    } catch {
        $healthy = $false
    }

    if (-not $healthy) {
        foreach ($nm in $installed) {
            $dst = Join-Path $LlamaDir $nm
            if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue }
        }
        foreach ($nm in $swappedOut) {
            $src = Join-Path $prevDir $nm
            if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination (Join-Path $LlamaDir $nm) -Force }
        }
        Remove-Item -LiteralPath $prevDir -Recurse -Force -ErrorAction SilentlyContinue
        return @{ Swapped = $false; RolledBack = $true }
    }

    return @{ Swapped = $true; RolledBack = $false; PrevDir = $prevDir }
}

Export-ModuleMember -Function Resolve-AiStackRoot, Resolve-AiStackPaths, Read-DotEnvFile, Assert-RequiredSecrets, Invoke-WithScopedEnv, Get-AiStackModules, Get-ComposeProfilesFromModules, Get-ComposeFileArgs, Test-AdminExists, Resolve-EffectiveComposePlan, Get-MemoryBudget, Write-Utf8NoBomLf, Get-InstallState, Set-InstallState, Split-CsvParam, Update-SessionPath, Get-Ipv4Cidr, Test-IsOneDrivePath, Get-BlockedModuleNames, Get-StoredBackendBind, Set-ComfyListenFlag, Test-BackendFirewallRules, Test-DockerLoopbackReachable, Get-BackendBindAddress, Set-OllamaHostConfig, Start-OllamaHost, Get-DesktopPath, Stop-ComfyUiProcess, Get-FirewallExePatterns, Invoke-FirewallRuleSync, Find-LocalPythonExe, Backup-StackState, Write-ManagedConfigFile, Get-BuildContextHash, Get-RepoStackVersion, Sync-PinnedGitRepo, Update-PinnedLlamaServer
