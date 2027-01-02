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

function Sync-LocalDockerImages {
    param(
        [Parameter(Mandatory = $true)]
        [string]$DockerDir,

        [string[]]$ActiveProfiles = @(),

        [string[]]$ComposeFileArgs = @("-f", "docker-compose.yml"),

        [Parameter(Mandatory = $true)]
        [hashtable]$ComposeEnv,

        [switch]$Rebuild,

        [scriptblock]$InspectImageFn = $null,

        [scriptblock]$BuildServiceFn = $null
    )
    $lastBuildHashFile = Join-Path $DockerDir ".last_build_hash"
    $buildHashes = [ordered]@{}
    if (Test-Path -LiteralPath $lastBuildHashFile) {
        try {
            $bhObj = Get-Content -LiteralPath $lastBuildHashFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($bp in $bhObj.PSObject.Properties) { $buildHashes[$bp.Name] = [string]$bp.Value }
        } catch {}
    }

    $localBuildServices = @()
    if ($ActiveProfiles -contains "voice") {
        $localBuildServices += @{ Service = "tts-router"; Image = "local/tts-router:2.1"; Context = (Join-Path $DockerDir "tts-router") }
    }
    if ($ActiveProfiles -contains "sandbox") {
        $localBuildServices += @{ Service = "mcp-web"; Image = "local/mcp-tools:1.2"; Context = (Join-Path $DockerDir "mcp-tools") }
        $localBuildServices += @{ Service = "jupyter"; Image = "local/jupyter-sandbox:1.0"; Context = (Join-Path $DockerDir "jupyter") }
    }

    $failures = New-Object System.Collections.Generic.List[string]
    $builtServices = New-Object System.Collections.Generic.List[string]

    if ($Rebuild) {
        return [ordered]@{
            BuiltServices = $builtServices.ToArray()
            Failures      = $failures.ToArray()
            Services      = $localBuildServices
            BuildHashes   = $buildHashes
            HashFile      = $lastBuildHashFile
        }
    }

    $builtContextHashes = @{}
    foreach ($svc in $localBuildServices) {
        $ctxHash = Get-BuildContextHash -ContextDir $svc.Context
        if ([string]::IsNullOrWhiteSpace($ctxHash)) { continue }
        $prevHash = if ($buildHashes.Contains($svc.Service)) { $buildHashes[$svc.Service] } else { "" }
        $imgExists = if ($null -ne $InspectImageFn) {
            [bool](& $InspectImageFn $svc.Image)
        } else {
            & docker image inspect $svc.Image *> $null
            ($LASTEXITCODE -eq 0)
        }
        if ((-not $imgExists) -or ($prevHash -ne $ctxHash)) {
            if ($builtContextHashes.ContainsKey($svc.Image) -and $builtContextHashes[$svc.Image] -eq $ctxHash) {
                $buildHashes[$svc.Service] = $ctxHash
                continue
            }
            if ($null -eq $ComposeEnv -or $ComposeEnv.Count -eq 0) {
                throw "Sync-LocalDockerImages requires a non-empty ComposeEnv hashtable with compose secrets."
            }
            Write-Host "      [BUILD] Context changed or image missing for $($svc.Service) ($($svc.Image)); rebuilding..." -ForegroundColor Cyan
            $bExit = 1
            if ($null -ne $BuildServiceFn) {
                $bExit = [int](& $BuildServiceFn $svc.Service $ComposeEnv)
            } else {
                Invoke-WithScopedEnv -SetEnv $ComposeEnv -RemoveEnv @("COMPOSE_PROFILES") -ScriptBlock {
                    Push-Location $DockerDir
                    & docker compose @ComposeFileArgs build $svc.Service
                    $script:bExit = $LASTEXITCODE
                    Pop-Location
                }
            }
            if ($bExit -eq 0) {
                $buildHashes[$svc.Service] = $ctxHash
                $builtContextHashes[$svc.Image] = $ctxHash
                $builtServices.Add($svc.Service)
            } elseif ($imgExists) {
                $msg = "Image build failed for $($svc.Service) (exit $bExit); starting stale existing image $($svc.Image)."
                Write-Host "      [WARN] $msg" -ForegroundColor Yellow
                $failures.Add($msg)
            } else {
                $msg = "Image build failed for $($svc.Service) (exit $bExit) and no existing image $($svc.Image) found."
                Write-Host "      [ERROR] $msg" -ForegroundColor Red
                $failures.Add($msg)
            }
        }
    }
    if ($buildHashes.Count -gt 0) {
        Write-Utf8NoBomLf -Path $lastBuildHashFile -Content (($buildHashes | ConvertTo-Json -Depth 3) + "`n")
    }
    return [ordered]@{
        BuiltServices = $builtServices.ToArray()
        Failures      = $failures.ToArray()
        Services      = $localBuildServices
        BuildHashes   = $buildHashes
        HashFile      = $lastBuildHashFile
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
    $repoFromMod = Split-Path -Parent $(if ($script:CommonScriptsDir) { $script:CommonScriptsDir } else { $PSScriptRoot })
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
