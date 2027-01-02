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
