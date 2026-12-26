function Resolve-AiStackRoot {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptDir,

        [string]$ExplicitRoot = ""
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitRoot)) {
        return $ExplicitRoot
    }
    if (
        (Test-Path (Join-Path $ScriptDir "open-webui\docker-compose.yml")) -or
        (Test-Path (Join-Path $ScriptDir "docker\docker-compose.yml"))
    ) {
        return $ScriptDir
    }
    return (Split-Path -Parent $ScriptDir)
}

function Resolve-AiStackPaths {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir
    )
    $dockerDir = if (Test-Path (Join-Path $RootDir "open-webui\docker-compose.yml")) {
        Join-Path $RootDir "open-webui"
    } else {
        Join-Path $RootDir "docker"
    }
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

        [bool]$LowRamMode = $false
    )
    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add("-f")
    $argsList.Add("docker-compose.yml")

    if ($Modules -notcontains "lan-https") {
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
    return $argsList.ToArray()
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

Export-ModuleMember -Function Resolve-AiStackRoot, Resolve-AiStackPaths, Read-DotEnvFile, Assert-RequiredSecrets, Invoke-WithScopedEnv, Get-AiStackModules, Get-ComposeProfilesFromModules, Get-ComposeFileArgs, Write-Utf8NoBomLf, Get-InstallState, Set-InstallState, Split-CsvParam, Update-SessionPath
