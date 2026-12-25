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

Export-ModuleMember -Function Resolve-AiStackRoot, Resolve-AiStackPaths, Read-DotEnvFile, Assert-RequiredSecrets, Invoke-WithScopedEnv
