# Cross-platform PowerShell unit & syntax tests (runs on Windows PowerShell 5.1 and pwsh 7+).
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$failures = New-Object System.Collections.Generic.List[string]

function Assert-True([bool]$Cond, [string]$Message) {
    if (-not $Cond) {
        $failures.Add($Message)
        Write-Host "[FAIL] $Message" -ForegroundColor Red
    }
    else {
        Write-Host "[OK]   $Message" -ForegroundColor Green
    }
}

# 1. Syntax-check every .ps1 and .psm1 under scripts/ and llama-server/
$psFiles = @()
foreach ($sub in @("scripts", "llama-server")) {
    $dir = Join-Path $repoRoot $sub
    if (Test-Path -LiteralPath $dir) {
        $psFiles += Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -in @(".ps1", ".psm1") }
    }
}
Assert-True ($psFiles.Count -ge 4) "Found at least 4 PowerShell scripts to parse ($($psFiles.Count) found)"
foreach ($f in $psFiles) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) "AST parse clean: $($f.Name)"
}

# 2. Unit-test scripts/Common.psm1
$commonPath = Join-Path $repoRoot "scripts\Common.psm1"
Import-Module $commonPath -Force

$resolvedFromScripts = Resolve-AiStackRoot -ScriptDir (Join-Path $repoRoot "scripts")
Assert-True ($resolvedFromScripts -eq $repoRoot) "Resolve-AiStackRoot from scripts/ resolves repo root"

$tmpEnv = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_stack_test_" + [guid]::NewGuid().ToString("N") + ".env")
try {
    @(
        "# comment line",
        "WEBUI_SECRET_KEY=abc123 # trailing inline comment",
        'JUPYTER_TOKEN="quoted#value" # comment after quote',
        "LLAMA_SERVER_API_KEY='single_quoted'"
    ) | Set-Content -LiteralPath $tmpEnv -Encoding UTF8

    $parsed = Read-DotEnvFile -EnvPath $tmpEnv
    Assert-True ($parsed["WEBUI_SECRET_KEY"] -eq "abc123") "Read-DotEnvFile strips unquoted inline comments"
    Assert-True ($parsed["JUPYTER_TOKEN"] -eq "quoted#value") "Read-DotEnvFile preserves # inside double quotes"
    Assert-True ($parsed["LLAMA_SERVER_API_KEY"] -eq "single_quoted") "Read-DotEnvFile strips matching single quotes"

    $okMap = Assert-RequiredSecrets -EnvMap $parsed -Keys @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY") -EnvPath $tmpEnv
    Assert-True ($okMap.Count -eq 3) "Assert-RequiredSecrets accepts valid secrets"

    $rejected = $false
    try {
        [void](Assert-RequiredSecrets -EnvMap @{ "JUPYTER_TOKEN" = "REPLACE_WITH_RANDOM_HEX" } -Keys @("JUPYTER_TOKEN") -EnvPath $tmpEnv)
    }
    catch {
        $rejected = $true
    }
    Assert-True $rejected "Assert-RequiredSecrets rejects REPLACE_WITH_ placeholder"

    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_A", "orig-a", "Process")
    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_B", "orig-b", "Process")
    $insideA = $null
    $insideB = $null
    Invoke-WithScopedEnv -SetEnv @{ "AI_TEST_SECRET_A" = "scoped-a" } -RemoveEnv @("AI_TEST_SECRET_B") -ScriptBlock {
        $script:insideA = [System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_A", "Process")
        $script:insideB = [System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_B", "Process")
    }
    Assert-True ($insideA -eq "scoped-a") "Invoke-WithScopedEnv sets scoped variable inside block"
    Assert-True ([string]::IsNullOrEmpty($insideB)) "Invoke-WithScopedEnv clears excluded variable inside block"
    Assert-True ([System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_A", "Process") -eq "orig-a") "Invoke-WithScopedEnv restores set variable after block"
    Assert-True ([System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_B", "Process") -eq "orig-b") "Invoke-WithScopedEnv restores cleared variable after block"
    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_A", $null, "Process")
    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_B", $null, "Process")
}
finally {
    Remove-Item -LiteralPath $tmpEnv -Force -ErrorAction SilentlyContinue
}

# 3. Unit-test CIDR inverter from harden_firewall.ps1 via AST extraction
$fwPath = if (Test-Path -LiteralPath (Join-Path $repoRoot "scripts\harden_firewall.ps1")) {
    Join-Path $repoRoot "scripts\harden_firewall.ps1"
} else {
    Join-Path $repoRoot "harden_firewall.ps1"
}
if (Test-Path -LiteralPath $fwPath) {
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($fwPath, [ref]$tokens, [ref]$parseErrors)
    $fnAsts = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
    foreach ($fn in $fnAsts) {
        if ($fn.Name -in @("ConvertTo-UInt32", "ConvertFrom-UInt32", "Get-InverseIpv4Ranges")) {
            Invoke-Expression $fn.Extent.Text
        }
    }
    $inv = @(Get-InverseIpv4Ranges @("192.168.1.0/24"))
    Assert-True ($inv.Count -eq 3) "Get-InverseIpv4Ranges excludes 127.0.0.0/8 and 192.168.1.0/24 (3 ranges)"
    Assert-True ($inv[0] -eq "0.0.0.0-126.255.255.255") "Get-InverseIpv4Ranges lower bound accurate"
    Assert-True ($inv[1] -eq "128.0.0.0-192.168.0.255") "Get-InverseIpv4Ranges middle range accurate"
    Assert-True ($inv[2] -eq "192.168.2.0-255.255.255.255") "Get-InverseIpv4Ranges upper bound accurate"
}

# 4. Unit-test modular Common.psm1 helpers
$defaultMods = @(Get-AiStackModules -EnvMap @{})
Assert-True ($defaultMods.Count -eq 8) "Get-AiStackModules defaults to all 8 modules when unset"
$coreOnly = @(Get-AiStackModules -EnvMap @{ "AI_STACK_MODULES" = "search" })
Assert-True (($coreOnly -contains "core") -and ($coreOnly -contains "search") -and ($coreOnly.Count -eq 2)) "Get-AiStackModules always includes core"
$profs = @(Get-ComposeProfilesFromModules -Modules @("core", "rag", "heavy-llm", "voice"))
Assert-True (($profs -join ",") -eq "rag,voice") "Get-ComposeProfilesFromModules maps only Docker profile modules"
$splitCsv = @(Split-CsvParam -Values @("z-image-gguf, chroma", "chroma"))
Assert-True (($splitCsv -join ",") -eq "z-image-gguf,chroma") "Split-CsvParam splits quoted CSV strings and deduplicates"

# 5. AST-extract and unit-test Probe-Hardware.ps1 tier sizing
$probePath = Join-Path $repoRoot "scripts\Probe-Hardware.ps1"
if (Test-Path -LiteralPath $probePath) {
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($probePath, [ref]$tokens, [ref]$parseErrors)
    foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if ($fn.Name -in @("Get-ThreadSizing", "Get-RecommendedTier")) {
            Invoke-Expression $fn.Extent.Text
        }
    }
    $t0 = Get-RecommendedTier -HasNvidia $false -VramMiB 0 -RamGiB 16
    Assert-True ($t0.tier -eq "T0" -and $t0.ollama_chat_model -eq "qwen3:4b" -and $t0.ollama_embed_model -eq "nomic-embed-text:latest" -and $t0.blocked_modules.ContainsKey("media")) "T0 CPU-only aligns with catalog and blocks media"

    $t2LowRam = Get-RecommendedTier -HasNvidia $true -VramMiB 8192 -RamGiB 8 -ComputeCap 8.9 -CudaVersion 13.0
    Assert-True ($t2LowRam.blocked_modules.ContainsKey("rag") -and $t2LowRam.blocked_modules.ContainsKey("voice") -and $t2LowRam.blocked_modules.ContainsKey("media")) "T2 8GB GPU + 8GB RAM blocks rag, voice, and media"

    $t1 = Get-RecommendedTier -HasNvidia $true -VramMiB 6144 -RamGiB 16 -ComputeCap 8.6 -CudaVersion 12.6
    Assert-True ($t1.tier -eq "T1" -and $t1.voice_model_id -eq "gemma4-voice:e2b") "T1 6GB uses dedicated gemma4-voice:e2b alias"

    $t2 = Get-RecommendedTier -HasNvidia $true -VramMiB 8192 -RamGiB 32 -ComputeCap 8.9 -CudaVersion 13.0
    Assert-True ($t2.tier -eq "T2" -and $t2.ollama_chat_model -eq "gemma4:e4b" -and ($t2.recommended_comfyui_pipelines -contains "z-image-gguf") -and $t2.blocked_modules.ContainsKey("heavy-llm")) "T2 8GB selects gemma4:e4b, z-image-gguf, and blocks heavy-llm even on 32GB RAM"

    $t3LowRam = Get-RecommendedTier -HasNvidia $true -VramMiB 12288 -RamGiB 16 -ComputeCap 8.9 -CudaVersion 13.0
    Assert-True ($t3LowRam.tier -eq "T3" -and $t3LowRam.low_ram_mode -and $t3LowRam.blocked_modules.ContainsKey("heavy-llm")) "T3 12GB + 16GB RAM enables low_ram_mode and blocks heavy-llm"

    $turing = Get-RecommendedTier -HasNvidia $true -VramMiB 12288 -RamGiB 32 -ComputeCap 7.5 -CudaVersion 12.6
    Assert-True ((-not $turing.use_sage_attention) -and ($turing.pytorch_cuda_index -like "*cu126")) "Turing CC 7.5 disables SageAttention and picks cu126"
}

# 6. Unit-test Init-StackConfig.ps1 (paths with spaces, UTF-8 no-BOM LF, secret preservation, .wslconfig merge)
$initPath = Join-Path $repoRoot "scripts\Init-StackConfig.ps1"
if (Test-Path -LiteralPath $initPath) {
    $tmpSpaceDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ai stack test " + [guid]::NewGuid().ToString("N"))
    $tmpWsl = Join-Path $tmpSpaceDir ".wslconfig"
    try {
        New-Item -ItemType Directory -Path (Join-Path $tmpSpaceDir "docker") -Force | Out-Null
        [System.IO.File]::WriteAllText($tmpWsl, "[wsl2]`nmemory=12GiB # user note`ncustomFlag=1`n", [System.Text.UTF8Encoding]::new($false))
        $tmpProbe = Join-Path $tmpSpaceDir "probe.json"
        $probeObj = @{
            gpu = @{ nvidia = @{ cuda_version = 12.6 } }
            network = @{ ip = "192.168.50.10"; subnet_cidr = "192.168.50.0/24" }
            recommendation = @{
                tier = "T2"; wsl_memory_gb = 8; low_ram_mode = $false; comfyui_flags = "--lowvram";
                ollama_embed_model = "bge-m3:latest"; voice_model_id = "gemma4-voice:e4b";
                pytorch_cuda_index = "https://download.pytorch.org/whl/cu126"; use_sage_attention = $false;
                threads = @{ reranker = 4; whisper = 4; docling = 2; piper = 2 }
            }
        }
        [System.IO.File]::WriteAllText($tmpProbe, ($probeObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
        & $initPath -RootDir $tmpSpaceDir -ProbeJson $tmpProbe -Modules "core,search,media,lan-https" -ComfyPipelines "z-image-gguf,chroma" -ChatModels "gemma4:e4b,qwen2.5-coder:7b" -WslConfigPath $tmpWsl | Out-Null

        $envOut = Join-Path $tmpSpaceDir "docker\.env"
        Assert-True (Test-Path -LiteralPath $envOut) "Init-StackConfig creates .env in space-containing path"
        $envBytes = [System.IO.File]::ReadAllBytes($envOut)
        Assert-True (-not ($envBytes[0] -eq 0xEF -and $envBytes[1] -eq 0xBB -and $envBytes[2] -eq 0xBF)) "Init-StackConfig writes UTF-8 without BOM"
        Assert-True (-not ([System.Text.Encoding]::UTF8.GetString($envBytes).Contains("`r`n"))) "Init-StackConfig writes LF line endings"

        $parsed1 = Read-DotEnvFile -EnvPath $envOut
        Assert-True ($parsed1["COMFYUI_PIPELINES"] -eq "z-image-gguf,chroma") "Init-StackConfig splits quoted CSV ComfyPipelines"
        Assert-True ($parsed1["ENABLE_IMAGE_GEN"] -eq "True") "Init-StackConfig sets ENABLE_IMAGE_GEN=True for quoted CSV ComfyPipelines"
        Assert-True ($parsed1["ENABLE_RAG_HYBRID_SEARCH"] -eq "False" -and $parsed1["RAG_RERANKING_MODEL"] -eq "") "Init-StackConfig disables hybrid search and reranker when rag off"
        Assert-True ($parsed1["TTS_FILTER_AVAILABLE_VOICES"] -eq "true") "Init-StackConfig sets TTS_FILTER_AVAILABLE_VOICES=true"
        Assert-True ($parsed1["ENABLE_HEAVY_LLM"] -eq "False") "Init-StackConfig sets ENABLE_HEAVY_LLM=False when heavy-llm off"
        $caddyRaw = Get-Content -LiteralPath (Join-Path $tmpSpaceDir "docker\Caddyfile") -Raw
        Assert-True (($caddyRaw -match 'auto_https disable_redirects') -and ($caddyRaw -match 'Permissions-Policy')) "Init-StackConfig Caddyfile includes global options and Permissions-Policy"
        $cfgJson = Get-Content -LiteralPath (Join-Path $tmpSpaceDir "stack.config.json") -Raw | ConvertFrom-Json
        Assert-True ((@($cfgJson.chat_models) -join ",") -eq "gemma4:e4b,qwen2.5-coder:7b") "Init-StackConfig persists custom chat_models in stack.config.json"
        Assert-True ($cfgJson.cuda_version -eq 12.6 -and $cfgJson.pytorch_cuda_index -like "*cu126" -and (-not $cfgJson.use_sage_attention)) "Init-StackConfig persists probed CUDA/PyTorch/SageAttention into stack.config.json"
        $st = Get-InstallState -RootDir $tmpSpaceDir
        Assert-True ($null -ne $st -and $st.stage -eq "config_initialized") "Init-StackConfig writes install-state.json"

        & $initPath -RootDir $tmpSpaceDir -Modules @("core", "search", "rag") -WslConfigPath $tmpWsl | Out-Null
        $parsed2 = Read-DotEnvFile -EnvPath $envOut
        Assert-True ($parsed1["WEBUI_SECRET_KEY"] -eq $parsed2["WEBUI_SECRET_KEY"]) "Init-StackConfig preserves existing secrets on Day-2 re-run"
        Assert-True ($parsed2["COMPOSE_PROFILES"] -eq "rag,search") "Init-StackConfig updates COMPOSE_PROFILES on Day-2 add"
        $cfgJson2 = Get-Content -LiteralPath (Join-Path $tmpSpaceDir "stack.config.json") -Raw | ConvertFrom-Json
        Assert-True ((@($cfgJson2.chat_models) -join ",") -eq "gemma4:e4b,qwen2.5-coder:7b") "Init-StackConfig preserves prior chat_models on Day-2 re-run"
        Assert-True ($cfgJson2.cuda_version -eq 12.6 -and (-not $cfgJson2.use_sage_attention)) "Init-StackConfig preserves CUDA/SageAttention on Day-2 re-run"

        $mergedWsl = Get-Content -LiteralPath $tmpWsl -Raw
        Assert-True (($mergedWsl -match 'memory=12GB') -and ($mergedWsl -match 'customFlag=1') -and (([regex]::Matches($mergedWsl, '(?m)^memory=')).Count -eq 1)) "Init-StackConfig handles GiB + inline comment without duplicates"

        # Day-2 partial update (-WebUiPort 3001 only) must preserve existing modules instead of wiping them
        & $initPath -RootDir $tmpSpaceDir -WebUiPort 3001 -WslConfigPath $tmpWsl | Out-Null
        $parsed3 = Read-DotEnvFile -EnvPath $envOut
        Assert-True ($parsed3["WEBUI_PORT"] -eq "3001" -and $parsed3["AI_STACK_MODULES"] -eq "core,search,rag") "Init-StackConfig preserves existing modules on partial Day-2 update (-WebUiPort 3001)"

        # OneDrive path guard
        $oneDriveBlocked = $false
        try {
            & $initPath -RootDir (Join-Path $tmpSpaceDir "OneDrive\AI") -SkipWslConfig -SkipState | Out-Null
        } catch {
            $oneDriveBlocked = ($_.Exception.Message -like "*OneDrive*")
        }
        Assert-True $oneDriveBlocked "Init-StackConfig refuses OneDrive-synced install root"

        # blocked_modules rejection + Turing recommended_comfyui_pipelines from probe.json
        $turingDir = Join-Path $tmpSpaceDir "turing_sub"
        New-Item -ItemType Directory -Path $turingDir -Force | Out-Null
        $turingProbe = Join-Path $turingDir "probe.json"
        @{
            gpu = @{ nvidia = @{ cuda_version = 12.6 } }
            network = @{ ip = "192.168.10.22"; subnet_cidr = "192.168.10.0/24" }
            recommendation = @{
                tier = "T3"; wsl_memory_gb = 8; low_ram_mode = $false
                comfyui_flags = "--lowvram"; ollama_embed_model = "bge-m3:latest"; voice_model_id = "gemma4-voice:e4b"
                pytorch_cuda_index = "https://download.pytorch.org/whl/cu126"; use_sage_attention = $false
                recommended_comfyui_pipelines = @("z-image-gguf", "chroma")
                blocked_modules = @{ "heavy-llm" = "8 GB VRAM cannot hold qwen4-35b-a3b without OOM" }
            }
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $turingProbe -Encoding UTF8

        $blockedRejected = $false
        try {
            & $initPath -RootDir $turingDir -ProbeJson $turingProbe -Modules "core,heavy-llm" -SkipWslConfig -SkipState | Out-Null
        } catch {
            $blockedRejected = ($_.Exception.Message -like "*blocked*")
        }
        Assert-True $blockedRejected "Init-StackConfig rejects blocked_modules object (PSCustomObject) from real probe.json schema"

        & $initPath -RootDir $turingDir -ProbeJson $turingProbe -Modules "core,media" -SkipWslConfig -SkipState | Out-Null
        $turingEnv = Read-DotEnvFile -EnvPath (Join-Path $turingDir "docker\.env")
        Assert-True ($turingEnv["COMFYUI_PIPELINES"] -eq "z-image-gguf,chroma") "Init-StackConfig applies recommended_comfyui_pipelines from probe.json for Turing GPUs"
        Assert-True ($null -ne (Get-Command Update-SessionPath -ErrorAction SilentlyContinue)) "Common.psm1 exports Update-SessionPath"

        # Removing media on Day-2 clears stale comfyui_pipelines, and non-tool model emits warning
        $warnList = @()
        & $initPath -RootDir $turingDir -ProbeJson $turingProbe -Modules "core,search" -ChatModels "deepseek-r1:14b" -SkipWslConfig -SkipState -WarningVariable warnList 3>$null | Out-Null
        $turingEnv2 = Read-DotEnvFile -EnvPath (Join-Path $turingDir "docker\.env")
        Assert-True ($turingEnv2["COMFYUI_PIPELINES"] -eq "") "Init-StackConfig clears COMFYUI_PIPELINES when media is removed on Day-2"
        Assert-True (($warnList -join " ") -like "*tool calling*") "Init-StackConfig warns when chosen ChatModels lack tool calling for search/sandbox/media"

        # T0 cuda_version = 0.0 is preserved (not treated as falsy 13.0)
        $t0Dir = Join-Path $tmpSpaceDir "t0_sub"
        New-Item -ItemType Directory -Path $t0Dir -Force | Out-Null
        $t0Probe = Join-Path $t0Dir "probe.json"
        @{
            gpu = @{ nvidia = @{ present = $false; cuda_version = 0.0 } }
            network = @{ ip = "192.168.10.22"; subnet_cidr = "192.168.10.0/24" }
            recommendation = @{ tier = "T0"; wsl_memory_gb = 4; low_ram_mode = $true; comfyui_flags = ""; ollama_embed_model = "nomic-embed-text:latest"; voice_model_id = ""; pytorch_cuda_index = ""; use_sage_attention = $false; blocked_modules = @{ "media" = "no GPU" } }
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $t0Probe -Encoding UTF8
        & $initPath -RootDir $t0Dir -ProbeJson $t0Probe -Modules "core,search" -SkipWslConfig -SkipState | Out-Null
        $t0Cfg = Get-Content -LiteralPath (Join-Path $t0Dir "stack.config.json") -Raw | ConvertFrom-Json
        Assert-True ($t0Cfg.cuda_version -eq 0.0) "Init-StackConfig preserves cuda_version = 0.0 on T0 CPU-only host"
    } finally {
        Remove-Item -LiteralPath $tmpSpaceDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 7. Dry-run Install-ModuleAssets.ps1 -Json disk preflight & multilingual voices.json planning (in clean temp root)
$installAssetsPath = Join-Path $repoRoot "scripts\Install-ModuleAssets.ps1"
$catJsonPath = Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json"
if (Test-Path -LiteralPath $installAssetsPath) {
    $cleanAssetsRoot = Join-Path $env:TEMP ("ai_assets_dry_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path (Join-Path $cleanAssetsRoot "comfyui") -Force | Out-Null
    try {
        $t2Json = & $installAssetsPath -RootDir $cleanAssetsRoot -CatalogPath $catJsonPath -Tier "T2" -Modules "core,voice,media" -ChatModels "gemma4:e4b,qwen2.5-coder:7b" -VoiceLanguages "en,es,fr" -ComfyPipelines "z-image-gguf,chroma" -DryRun -Json | ConvertFrom-Json
        Assert-True ($t2Json.total_download_gb -gt 30 -and $t2Json.estimated_c_docker_gb -ge 15 -and $t2Json.comfyui_dir -like "*ComfyUI-app") "Install-ModuleAssets -DryRun -Json splits quoted CSV, computes Ollama + C: Docker GB, and uses ComfyUI-app"
        Assert-True ((@($t2Json.extra_voices_json_entries) -contains "davefx") -and (@($t2Json.extra_voices_json_entries) -contains "siwis")) "Install-ModuleAssets plans voices.json entries for es/fr"

        $t3Json = & $installAssetsPath -RootDir $cleanAssetsRoot -CatalogPath $catJsonPath -Tier "T3" -Modules @("core", "heavy-llm", "media") -ComfyPipelines @("wan-video") -DryRun -Json | ConvertFrom-Json
        Assert-True ($t3Json.total_download_gb -gt 55 -and $t3Json.download_count -ge 15) "Install-ModuleAssets -DryRun -Json includes heavy-llm and wan-video + MMAudio"

        # Old CUDA / CPU-only stack.config.json (cuda_version=0.0, pytorch_cuda_index="") must NOT fall back to cu130
        @{ tier = "T0"; modules = @("core", "media"); cuda_version = 0.0; pytorch_cuda_index = ""; use_sage_attention = $false } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $cleanAssetsRoot "stack.config.json") -Encoding UTF8
        $emptyCudaBlocked = $false
        try {
            & $installAssetsPath -RootDir $cleanAssetsRoot -CatalogPath $catJsonPath -DryRun | Out-Null
        } catch {
            $emptyCudaBlocked = ($_.Exception.Message -like "*pytorch_cuda_index*")
        }
        Assert-True $emptyCudaBlocked "Install-ModuleAssets preserves empty pytorch_cuda_index and blocks CUDA < 12.4"
    } finally {
        Remove-Item -LiteralPath $cleanAssetsRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 8. Unit-test Get-CuratedModels.ps1 filtering by VRAM, RAM, and RequireTools
$curatedPath = Join-Path $repoRoot "scripts\Get-CuratedModels.ps1"
if (Test-Path -LiteralPath $curatedPath) {
    $c8 = & $curatedPath -RootDir $repoRoot -Tier "T2" -VramGb 8 -RamGb 16 -Json | ConvertFrom-Json
    $c8Coding = @($c8.by_role.coding | ForEach-Object { $_.tag })
    Assert-True (($c8Coding -contains "qwen2.5-coder:7b") -and ($c8Coding -notcontains "qwen2.5-coder:14b")) "Get-CuratedModels 8GB includes 7B coder and excludes 14B coder"

    $c12Tools = & $curatedPath -RootDir $repoRoot -Tier "T3" -VramGb 11.99 -RamGb 32 -RequireTools -Json | ConvertFrom-Json
    $c12Reas = @($c12Tools.by_role.reasoning | ForEach-Object { $_.tag })
    $c12Gen = @($c12Tools.by_role.general | ForEach-Object { $_.tag })
    Assert-True (($c12Gen -contains "gemma4:12b") -and $c12Tools.heavy_llm_eligible) "Get-CuratedModels 11.99 GB (12282 MiB) includes 12GB models and heavy-llm"
    Assert-True (($c12Reas -contains "qwen3:14b") -and ($c12Reas -notcontains "deepseek-r1:14b") -and ($c12Reas -notcontains "phi4:14b")) "Get-CuratedModels -RequireTools excludes non-tool reasoning models"

    $c799 = & $curatedPath -RootDir $repoRoot -Tier "T2" -VramGb 7.99 -RamGb 16 -Json | ConvertFrom-Json
    $c799Gen = @($c799.by_role.general | ForEach-Object { $_.tag })
    Assert-True ($c799Gen -contains "gemma4:e4b") "Get-CuratedModels 7.99 GB (8188 MiB) includes 8GB models"

    # Turing CC 7.5 probe excludes BF16 z-image in favor of z-image-gguf
    $turingProbe2 = Join-Path $env:TEMP ("turing_probe_" + [guid]::NewGuid().ToString("N") + ".json")
    try {
        @{
            gpu = @{ nvidia = @{ present = $true; vram_total_mib = 12288; compute_cap = 7.5 } }
            ram = @{ total_gib = 32 }
            recommendation = @{ tier = "T3" }
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $turingProbe2 -Encoding UTF8
        $cTur = & $curatedPath -RootDir $repoRoot -ProbeJson $turingProbe2 -Json | ConvertFrom-Json
        $cTurPipes = @($cTur.comfyui_pipelines | ForEach-Object { $_.id })
        Assert-True (($cTurPipes -contains "z-image-gguf") -and ($cTurPipes -notcontains "z-image")) "Get-CuratedModels excludes BF16 z-image on Turing (CC 7.5)"
    } finally {
        Remove-Item -LiteralPath $turingProbe2 -Force -ErrorAction SilentlyContinue
    }
}

# 9. Test Setup-AI-Workstation.ps1 approval gate, plan output, and Install-ModuleAssets stack.config.json guard
$setupPath = Join-Path $repoRoot "scripts\Setup-AI-Workstation.ps1"
if (Test-Path -LiteralPath $setupPath) {
    $null = & powershell -NoProfile -ExecutionPolicy Bypass -File $setupPath -Phase apply -RootDir $repoRoot 2>$null
    Assert-True ($LASTEXITCODE -eq 2) "Setup-AI-Workstation -Phase apply refuses to run without -Approved (exit 2)"

    $planProbe = Join-Path $env:TEMP ("plan_probe_" + [guid]::NewGuid().ToString("N") + ".json")
    try {
        @{
            cpu = @{ wmi_available = $true }
            gpu = @{ nvidia = @{ present = $true; vram_total_mib = 8188; compute_cap = 8.9 }; non_nvidia_gpu_detected = $false; high_vram_in_use = $false }
            ram = @{ total_gib = 16 }
            tools = @{ wsl = @{ wsl_enabled = $true } }
            occupied_ports = @{ "3000" = "node" }
            network = @{ interface = "Ethernet"; network_category = "Private" }
            recommendation = @{ tier = "T2"; recommended_modules = @("core", "search"); blocked_modules = @{ "heavy-llm" = "8 GB VRAM" } }
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $planProbe -Encoding UTF8
        $planOut = (& $setupPath -Phase plan -RootDir $repoRoot -ProbeJson $planProbe -Json) -join "`n" | ConvertFrom-Json
        Assert-True ($planOut.suggested_port -eq 3001 -and $planOut.next_command -like "*-Phase apply*" -and $planOut.next_command -like "*-Approved*") "Setup-AI-Workstation -Phase plan detects busy port 3000 and emits -Approved next_command"
    } finally {
        Remove-Item -LiteralPath $planProbe -Force -ErrorAction SilentlyContinue
    }
}

# 10. Test Uninstall-AI-Stack -PurgeModels preserves user files, LoRAs, output/input/user, ollama\models, and docker\data (Step 14)
$uninstallPath = Join-Path $repoRoot "scripts\Uninstall-AI-Stack.ps1"
if (Test-Path -LiteralPath $uninstallPath) {
    $uDir = Join-Path $env:TEMP ("ai_uninst_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path (Join-Path $uDir "docker\data"), (Join-Path $uDir "ollama\models"), (Join-Path $uDir "ComfyUI-app\output"), (Join-Path $uDir "ComfyUI-app\input"), (Join-Path $uDir "ComfyUI-app\user\default\workflows"), (Join-Path $uDir "ComfyUI-app\models\loras"), (Join-Path $uDir "ComfyUI-app\models\unet"), (Join-Path $uDir "ComfyUI-app\.venv"), (Join-Path $uDir "state") -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $uDir "docker\docker-compose.yml") -Value "services: {}" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "ComfyUI-app\output\user_render.png") -Value "png" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "ComfyUI-app\user\default\workflows\custom.json") -Value "{}" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "ComfyUI-app\models\loras\my_lora.safetensors") -Value "lora" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "ComfyUI-app\models\unet\z-image-turbo-Q4_K_M.gguf") -Value "cat-weight" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "ComfyUI-app\.venv\pyvenv.cfg") -Value "home=" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "ollama\models\user-own-blob") -Value "own" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $uDir "state\installed-ollama-models.json") -Value '{"schema_version":1,"tags":["gemma4:e4b"]}' -Encoding UTF8
    $catPathReal = Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json"
    try {
        $pmDry = (& $uninstallPath -RootDir $uDir -CatalogPath $catPathReal -PurgeModels -DryRun 6>&1 | Out-String)
        Assert-True (($pmDry -like "*z-image-turbo-Q4_K_M.gguf*") -and ($pmDry -like "*ollama rm gemma4:e4b*") -and ($pmDry -notlike "*docker\data*")) "Step14: Uninstall -PurgeModels -DryRun targets catalog weights + tracked tag only"
        Assert-True (Test-Path -LiteralPath (Join-Path $uDir "ComfyUI-app\models\unet\z-image-turbo-Q4_K_M.gguf")) "Step14: -DryRun deletes nothing"

        # Execute real -PurgeModels on fake temp install folder with a stubbed Stop/ollama in a child pwsh
        $fakeBin = Join-Path $uDir "fakebin"
        New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
        $olLog = Join-Path $uDir "ollama_rm.log"
        Set-Content -LiteralPath (Join-Path $fakeBin "ollama.cmd") -Value "@echo %*>> `"$olLog`"`r`n@exit /b 0" -Encoding ASCII
        $prevPath = $env:PATH
        $env:PATH = "$fakeBin;$prevPath"
        try {
            $pmReal = (& $uninstallPath -RootDir $uDir -CatalogPath $catPathReal -PurgeModels 6>&1 | Out-String)
        } finally {
            $env:PATH = $prevPath
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $uDir "ComfyUI-app\models\unet\z-image-turbo-Q4_K_M.gguf"))) "Step14: catalog weight removed by -PurgeModels"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $uDir "ComfyUI-app\.venv"))) "Step14: ComfyUI-app\.venv removed by -PurgeModels"
        Assert-True (Test-Path -LiteralPath (Join-Path $uDir "ComfyUI-app\output\user_render.png")) "Step14: user output image survives -PurgeModels"
        Assert-True (Test-Path -LiteralPath (Join-Path $uDir "ComfyUI-app\user\default\workflows\custom.json")) "Step14: user workflow survives -PurgeModels"
        Assert-True (Test-Path -LiteralPath (Join-Path $uDir "ComfyUI-app\models\loras\my_lora.safetensors")) "Step14: user LoRA survives -PurgeModels"
        Assert-True (Test-Path -LiteralPath (Join-Path $uDir "ollama\models\user-own-blob")) "Step14: ollama\models directory and untracked blob survive -PurgeModels"
        Assert-True ($pmReal -like "*KEPT*" -and (Test-Path -LiteralPath $olLog) -and ((Get-Content -LiteralPath $olLog -Raw) -match 'rm gemma4:e4b')) "Step14: only tracked Ollama tag passed to ollama rm and kept files listed"

        $puOut = (& $uninstallPath -RootDir $uDir -PurgeUserData -DryRun 6>&1 | Out-String)
        Assert-True ($puOut -like "*docker\data*") "Uninstall-AI-Stack -PurgeUserData explicitly targets docker\data"
    } finally {
        Remove-Item -LiteralPath $uDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (Test-Path -LiteralPath $installAssetsPath) {
    $cSimDir = Join-Path $env:TEMP ("ai_cdrive_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $cSimDir -Force | Out-Null
    try {
        $cPlan = & $installAssetsPath -RootDir $cSimDir -CatalogPath (Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json") -Tier "T2" -Modules "core,search" -DryRun -Json | ConvertFrom-Json
        Assert-True ($cPlan.same_drive_as_c -eq $true) "Install-ModuleAssets detects when RootDir is on C: and combines download + Docker C: budget"
    } finally {
        Remove-Item -LiteralPath $cSimDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (Test-Path -LiteralPath $installAssetsPath) {
    $emptyDir = Join-Path $env:TEMP ("ai_no_cfg_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
    try {
        $missingCfgCaught = $false
        try {
            & $installAssetsPath -RootDir $emptyDir -CatalogPath (Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json") -DryRun | Out-Null
        } catch {
            $missingCfgCaught = ($_.Exception.Message -like "*stack.config.json*")
        }
        Assert-True $missingCfgCaught "Install-ModuleAssets fails fast when stack.config.json is missing and no explicit -Modules/-Tier passed"
    } finally {
        Remove-Item -LiteralPath $emptyDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 11. Regression tests for shared helpers, T5 16GB RAM gate, Day-2 port 3000 preservation, ComfyUI weight dedup, and WSL2 firewall pool
Assert-True ($null -ne (Get-Command Get-Ipv4Cidr -ErrorAction SilentlyContinue)) "Common.psm1 exports Get-Ipv4Cidr"
Assert-True ($null -ne (Get-Command Test-IsOneDrivePath -ErrorAction SilentlyContinue)) "Common.psm1 exports Test-IsOneDrivePath"
Assert-True ($null -ne (Get-Command Get-BlockedModuleNames -ErrorAction SilentlyContinue)) "Common.psm1 exports Get-BlockedModuleNames"
Assert-True ($null -ne (Get-Command Start-OllamaHost -ErrorAction SilentlyContinue)) "Common.psm1 exports Start-OllamaHost"
Assert-True ($null -ne (Get-Command Get-DesktopPath -ErrorAction SilentlyContinue)) "Common.psm1 exports Get-DesktopPath"
Assert-True ($null -ne (Get-Command Stop-ComfyUiProcess -ErrorAction SilentlyContinue)) "Common.psm1 exports Stop-ComfyUiProcess"
Assert-True ((Get-Ipv4Cidr -IpAddress "172.28.145.1" -PrefixLength 20) -eq "172.28.144.0/20") "Get-Ipv4Cidr computes 172.28.144.0/20 accurately"

if (Test-Path -LiteralPath $probePath) {
    $t5LowRam = Get-RecommendedTier -HasNvidia $true -VramMiB 24576 -RamGiB 16 -ComputeCap 8.9 -CudaVersion 13.0
    Assert-True ($t5LowRam.tier -eq "T5" -and $t5LowRam.ollama_chat_model -eq "gemma4:12b" -and $t5LowRam.blocked_modules.ContainsKey("heavy-llm") -and ($t5LowRam.recommended_comfyui_pipelines -notcontains "qwen-edit") -and ($t5LowRam.recommended_comfyui_pipelines -notcontains "wan-video")) "T5 24GB GPU + 16GB RAM gates heavy-llm, qwen-edit, wan-video and uses gemma4:12b"
    $t2Igpu15 = Get-RecommendedTier -HasNvidia $true -VramMiB 8188 -RamGiB 15 -ComputeCap 8.9 -CudaVersion 13.0
    Assert-True (-not $t2Igpu15.blocked_modules.ContainsKey("rag")) "15 GiB RAM (16 GB iGPU laptop) is not falsely downgraded"
    $t3Igpu31 = Get-RecommendedTier -HasNvidia $true -VramMiB 12282 -RamGiB 31 -ComputeCap 8.9 -CudaVersion 13.0
    Assert-True (-not $t3Igpu31.blocked_modules.ContainsKey("heavy-llm")) "31 GiB RAM (32 GB iGPU desktop) keeps heavy-llm eligible"
}

if (Test-Path -LiteralPath $setupPath) {
    $day2Dir = Join-Path $env:TEMP ("ai_day2_port_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path (Join-Path $day2Dir "skills\local-ai-workstation\references") -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json") -Destination (Join-Path $day2Dir "skills\local-ai-workstation\references\model-catalog.json") -Force
    try {
        @{ webui_port = 3000; tier = "T3"; modules = @("core", "search") } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $day2Dir "stack.config.json") -Encoding UTF8
        $day2Probe = Join-Path $day2Dir "probe.json"
        @{
            cpu = @{ wmi_available = $true }
            gpu = @{ nvidia = @{ present = $true; vram_total_mib = 12282; compute_cap = 8.9 }; non_nvidia_gpu_detected = $false; high_vram_in_use = $false }
            ram = @{ total_gib = 32 }
            tools = @{ wsl = @{ wsl_enabled = $true } }
            occupied_ports = @{ "3000" = "com.docker.backend" }
            network = @{ interface = "Ethernet"; network_category = "Private" }
            recommendation = @{ tier = "T3"; recommended_modules = @("core", "search"); blocked_modules = @{} }
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $day2Probe -Encoding UTF8
        $day2Plan = (& $setupPath -Phase plan -RootDir $day2Dir -ProbeJson $day2Probe -Json) -join "`n" | ConvertFrom-Json
        Assert-True ($day2Plan.suggested_port -eq 3000 -and $day2Plan.next_command -notlike "*-WebUiPort 3001*") "Setup-AI-Workstation -Phase plan preserves existing port 3000 on Day-2 runs"
    } finally {
        Remove-Item -LiteralPath $day2Dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (Test-Path -LiteralPath $installAssetsPath) {
    $catObj = Get-Content -LiteralPath (Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $uniqueExpected = @(@($catObj.comfyui_pipelines.'z-image-gguf'.assets) + @($catObj.comfyui_pipelines.chroma.assets) | ForEach-Object { $_.rel_path } | Select-Object -Unique).Count
    $rawExpected = @($catObj.comfyui_pipelines.'z-image-gguf'.assets).Count + @($catObj.comfyui_pipelines.chroma.assets).Count
    $dedupPlan = & $installAssetsPath -RootDir $repoRoot -CatalogPath (Join-Path $repoRoot "skills\local-ai-workstation\references\model-catalog.json") -Tier "T2" -Modules "core,media" -ComfyPipelines "z-image-gguf,chroma" -DryRun -Json | ConvertFrom-Json
    Assert-True ($dedupPlan.download_count -le $uniqueExpected -and $uniqueExpected -lt $rawExpected) "Install-ModuleAssets deduplicates shared ComfyUI weights across pipelines ($($dedupPlan.download_count) <= $uniqueExpected < $rawExpected)"
}

if (Test-Path -LiteralPath $initPath) {
    $decWsl = Join-Path $env:TEMP ("ai_dec_wsl_" + [guid]::NewGuid().ToString("N") + ".conf")
    try {
        Set-Content -LiteralPath $decWsl -Value "[wsl2]`nmemory=8.5GB`nswap=4GB`n" -Encoding UTF8
        $tmpDecRoot = Join-Path $env:TEMP ("ai_dec_root_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tmpDecRoot -Force | Out-Null
        & $initPath -RootDir $tmpDecRoot -Modules "core,search" -Tier "T3" -WslMemoryGb 8 -WslConfigPath $decWsl -SkipState | Out-Null
        $decRaw = Get-Content -LiteralPath $decWsl -Raw
        Assert-True (($decRaw -match 'memory=8\.5GB') -and (([regex]::Matches($decRaw, '(?m)^memory=')).Count -eq 1)) "Init-StackConfig preserves decimal memory=8.5GB without duplicating line"
    } finally {
        Remove-Item -LiteralPath $decWsl -Force -ErrorAction SilentlyContinue
        if ($tmpDecRoot) { Remove-Item -LiteralPath $tmpDecRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

$fwRaw = Get-Content -LiteralPath $fwPath -Raw -Encoding UTF8
Assert-True (($fwRaw -match "172\.16\.0\.0/12") -and ($fwRaw -match "InterfaceAlias") -and ($fwRaw -match "RemoteAccess")) "harden_firewall.ps1 preserves full WSL2 NAT pool while pinning Allow rules to vEthernet*"

# 12. WP1: backend bind address, firewall guard, step order, and prereq isolation
$wp1Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_wp1_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path (Join-Path $wp1Dir "docker") -Force | Out-Null
try {
    @{ tier = "T3"; modules = @("core", "media"); comfyui_flags = "--listen 127.0.0.1 --port 8188" } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $wp1Dir "stack.config.json") -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $wp1Dir "docker\.env") -Value "COMFYUI_FLAGS=--listen 127.0.0.1 --port 8188`n" -Encoding UTF8

    # Probe succeeds -> loopback chosen and stored
    $bLoop = Get-BackendBindAddress -RootDir $wp1Dir -ProbeScriptBlock { $true } -CheckRulesScriptBlock { $false }
    Assert-True ($bLoop -eq "127.0.0.1") "WP1: Get-BackendBindAddress chooses 127.0.0.1 when loopback probe succeeds"
    Assert-True ((Get-StoredBackendBind -RootDir $wp1Dir) -eq "127.0.0.1") "WP1: backend_bind=127.0.0.1 persisted in stack.config.json"

    # Probe fails + no firewall rules -> 0.0.0.0 refused
    $refused = $false
    try {
        [void](Get-BackendBindAddress -RootDir $wp1Dir -ProbeScriptBlock { $false } -CheckRulesScriptBlock { $false })
    } catch {
        $refused = ($_.Exception.Message -like "*0.0.0.0*")
    }
    Assert-True $refused "WP1: Get-BackendBindAddress refuses 0.0.0.0 when firewall rules are missing"

    # Probe fails + -SkipFirewall (no -AcceptUnprotectedBackends) -> stays on loopback
    $bSkip = Get-BackendBindAddress -RootDir $wp1Dir -SkipFirewall -ProbeScriptBlock { $false } -CheckRulesScriptBlock { $false }
    Assert-True ($bSkip -eq "127.0.0.1") "WP1: -SkipFirewall stays on 127.0.0.1 without -AcceptUnprotectedBackends"

    # Probe fails + firewall rules present -> 0.0.0.0 allowed and updates ComfyUI listen flag
    $bAll = Get-BackendBindAddress -RootDir $wp1Dir -ProbeScriptBlock { $false } -CheckRulesScriptBlock { $true }
    Assert-True ($bAll -eq "0.0.0.0") "WP1: Get-BackendBindAddress allows 0.0.0.0 when firewall rules exist"
    $envAfter = Read-DotEnvFile -EnvPath (Join-Path $wp1Dir "docker\.env")
    Assert-True ($envAfter["COMFYUI_FLAGS"] -like "*--listen 0.0.0.0*") "WP1: Get-BackendBindAddress updates COMFYUI_FLAGS --listen to stored bind"

    # Install-Prereqs.ps1 must not set OLLAMA_HOST
    $prereqRaw = Get-Content -LiteralPath (Join-Path $repoRoot "scripts\Install-Prereqs.ps1") -Raw -Encoding UTF8
    Assert-True (($prereqRaw -notmatch 'SetEnvironmentVariable.*OLLAMA_HOST') -and ($prereqRaw -notmatch 'Start-OllamaHost')) "WP1: Install-Prereqs.ps1 never modifies OLLAMA_HOST or restarts Ollama"

    # Setup-AI-Workstation.ps1 apply order: firewall ([4/7]) before Ollama ([5/7]) and assets ([6/7])
    $setupRaw = Get-Content -LiteralPath (Join-Path $repoRoot "scripts\Setup-AI-Workstation.ps1") -Raw -Encoding UTF8
    $idxFw = $setupRaw.IndexOf("[4/7] Checking Windows Firewall")
    $idxOl = $setupRaw.IndexOf("[5/7] Choosing backend bind address")
    $idxAs = $setupRaw.IndexOf("[6/7] Downloading/installing module assets")
    Assert-True ($idxFw -gt 0 -and $idxOl -gt $idxFw -and $idxAs -gt $idxOl) "WP1: Setup-AI-Workstation -Phase apply runs Firewall -> Bind/Ollama -> Assets"
} finally {
    Remove-Item -LiteralPath $wp1Dir -Recurse -Force -ErrorAction SilentlyContinue
}

# 13. WP2: No unclaimed admin on the LAN (no DB, DB without admin, DB with admin)
$wp2Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_wp2_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path (Join-Path $wp2Dir "docker\data") -Force | Out-Null
Set-Content -LiteralPath (Join-Path $wp2Dir "docker\docker-compose.yml") -Value "services: {}`n" -Encoding UTF8
Set-Content -LiteralPath (Join-Path $wp2Dir "docker\docker-compose.localhost.yml") -Value "services: {}`n" -Encoding UTF8
try {
    $wp2Docker = Join-Path $wp2Dir "docker"
    # Case 1: no DB
    $hasAdminNoDb = Test-AdminExists -DockerDir $wp2Docker -QueryScriptBlock { param($p) 1 }
    Assert-True (-not $hasAdminNoDb) "WP2: Test-AdminExists returns false when webui.db is missing"
    $planNoDb = Resolve-EffectiveComposePlan -DockerDir $wp2Docker -Modules @("core", "search", "lan-https") -WebUiPort "3000" -AdminExists $hasAdminNoDb
    Assert-True ((-not $planNoDb.EffectiveLanHttps) -and ($planNoDb.ActiveProfiles -notcontains "lan-https") -and ($planNoDb.ComposeFileArgs -contains "docker-compose.localhost.yml") -and ($planNoDb.CorsOverride -eq "http://localhost:3000;http://127.0.0.1:3000") -and ($planNoDb.Notice -eq "LAN access stays off until you create the admin account at http://localhost:3000")) "WP2: no DB holds off lan-https, uses localhost overlay, and sets localhost CORS"

    # Case 2: DB exists, 0 admins
    Set-Content -LiteralPath (Join-Path $wp2Docker "data\webui.db") -Value "stub" -Encoding UTF8
    $hasAdminZero = Test-AdminExists -DockerDir $wp2Docker -QueryScriptBlock { param($p) 0 }
    Assert-True (-not $hasAdminZero) "WP2: Test-AdminExists returns false when DB has 0 admins"
    $planNoAdmin = Resolve-EffectiveComposePlan -DockerDir $wp2Docker -Modules @("core", "search", "lan-https") -WebUiPort "3001" -AdminExists $hasAdminZero
    Assert-True ((-not $planNoAdmin.EffectiveLanHttps) -and ($planNoAdmin.ActiveProfiles -notcontains "lan-https") -and ($planNoAdmin.ComposeFileArgs -contains "docker-compose.localhost.yml") -and ($planNoAdmin.CorsOverride -eq "http://localhost:3001;http://127.0.0.1:3001")) "WP2: DB without admin holds off lan-https and applies localhost overlay"

    # Case 3: DB exists, 1 admin
    $hasAdminOne = Test-AdminExists -DockerDir $wp2Docker -QueryScriptBlock { param($p) 1 }
    Assert-True $hasAdminOne "WP2: Test-AdminExists returns true when DB has >=1 admin"
    $planWithAdmin = Resolve-EffectiveComposePlan -DockerDir $wp2Docker -Modules @("core", "search", "lan-https") -WebUiPort "3000" -AdminExists $hasAdminOne
    Assert-True ($planWithAdmin.EffectiveLanHttps -and ($planWithAdmin.ActiveProfiles -contains "lan-https") -and ($planWithAdmin.ComposeFileArgs -notcontains "docker-compose.localhost.yml") -and ($null -eq $planWithAdmin.CorsOverride)) "WP2: DB with admin enables lan-https and omits localhost overlay"
} finally {
    Remove-Item -LiteralPath $wp2Dir -Recurse -Force -ErrorAction SilentlyContinue
}

# 14. WP5: Verified downloads (good hash, bad hash, truncated, resumed, mismatched legacy)
if (Test-Path -LiteralPath $installAssetsPath) {
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($installAssetsPath, [ref]$tokens, [ref]$parseErrors)
    foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if ($fn.Name -in @("Get-AssetManifest", "Save-AssetManifest", "Test-AssetFileIntegrity", "Invoke-ResumableDownload")) {
            Invoke-Expression $fn.Extent.Text
        }
    }
    $wp5Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_wp5_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $wp5Dir -Force | Out-Null
    try {
        $payload = [System.Text.Encoding]::UTF8.GetBytes("verified-model-payload-1234567890")
        $shaAlg = [System.Security.Cryptography.SHA256]::Create()
        $goodSha = ([BitConverter]::ToString($shaAlg.ComputeHash($payload)) -replace '-', '').ToLowerInvariant()
        $shaAlg.Dispose()
        $goodSize = [long]$payload.Length
        $manPath = Join-Path $wp5Dir "asset-manifest.json"
        $man = @{}

        # Good hash
        $goodDest = Join-Path $wp5Dir "good.bin"
        Invoke-ResumableDownload -Url "https://example.invalid/good.bin" -DestPath $goodDest -ExpectedSizeBytes $goodSize -ExpectedSha256 $goodSha -Manifest $man -ManifestPath $manPath -DownloaderScriptBlock {
            param($u, $part, $res)
            [System.IO.File]::WriteAllBytes($part, $payload)
        }
        Assert-True ((Test-Path -LiteralPath $goodDest) -and (Test-Path -LiteralPath $manPath)) "WP5: good hash saves file and records asset-manifest.json"

        # Bad hash fails after 1 retry and leaves no dest or .part
        $badDest = Join-Path $wp5Dir "bad.bin"
        $badAttempts = 0
        $badFailed = $false
        try {
            Invoke-ResumableDownload -Url "https://example.invalid/bad.bin" -DestPath $badDest -ExpectedSizeBytes $goodSize -ExpectedSha256 $goodSha -DownloaderScriptBlock {
                param($u, $part, $res)
                $script:badAttempts++
                [System.IO.File]::WriteAllBytes($part, [System.Text.Encoding]::UTF8.GetBytes("corrupted-payload-123456789012345"))
            }
        } catch {
            $badFailed = $true
        }
        Assert-True ($badFailed -and $badAttempts -eq 2 -and (-not (Test-Path -LiteralPath $badDest)) -and (-not (Test-Path -LiteralPath "$badDest.part"))) "WP5: bad hash retries once, fails, and deletes .part"

        # Truncated file rejected
        $truncDest = Join-Path $wp5Dir "trunc.bin"
        $truncFailed = $false
        try {
            Invoke-ResumableDownload -Url "https://example.invalid/trunc.bin" -DestPath $truncDest -ExpectedSizeBytes $goodSize -ExpectedSha256 $goodSha -DownloaderScriptBlock {
                param($u, $part, $res)
                [System.IO.File]::WriteAllBytes($part, [System.Text.Encoding]::UTF8.GetBytes("short"))
            }
        } catch {
            $truncFailed = $true
        }
        Assert-True $truncFailed "WP5: truncated download is rejected"

        # Resumed .part file succeeds on first attempt when completed
        $resDest = Join-Path $wp5Dir "resumed.bin"
        [System.IO.File]::WriteAllBytes("$resDest.part", $payload[0..9])
        Invoke-ResumableDownload -Url "https://example.invalid/resumed.bin" -DestPath $resDest -ExpectedSizeBytes $goodSize -ExpectedSha256 $goodSha -DownloaderScriptBlock {
            param($u, $part, $res)
            $existing = [System.IO.File]::ReadAllBytes($part)
            $full = New-Object byte[] ($existing.Length + ($payload.Length - $existing.Length))
            [Array]::Copy($existing, 0, $full, 0, $existing.Length)
            [Array]::Copy($payload, $existing.Length, $full, $existing.Length, $payload.Length - $existing.Length)
            [System.IO.File]::WriteAllBytes($part, $full)
        }
        Assert-True (Test-Path -LiteralPath $resDest) "WP5: resumed .part file verifies and renames cleanly"

        # Mismatched legacy file blocked without -ReplaceMismatchedFile, replaced with it
        $legDest = Join-Path $wp5Dir "legacy.bin"
        [System.IO.File]::WriteAllBytes($legDest, [System.Text.Encoding]::UTF8.GetBytes("old-legacy-bytes"))
        $legBlocked = $false
        try {
            Invoke-ResumableDownload -Url "https://example.invalid/legacy.bin" -DestPath $legDest -ExpectedSizeBytes $goodSize -ExpectedSha256 $goodSha -DownloaderScriptBlock {
                param($u, $part, $res)
                [System.IO.File]::WriteAllBytes($part, $payload)
            }
        } catch {
            $legBlocked = ($_.Exception.Message -like "*ReplaceMismatched*")
        }
        Assert-True $legBlocked "WP5: mismatched legacy file stops without -ReplaceMismatched"
        Invoke-ResumableDownload -Url "https://example.invalid/legacy.bin" -DestPath $legDest -ExpectedSizeBytes $goodSize -ExpectedSha256 $goodSha -ReplaceMismatchedFile -DownloaderScriptBlock {
            param($u, $part, $res)
            [System.IO.File]::WriteAllBytes($part, $payload)
        }
        Assert-True ((Get-FileHash -LiteralPath $legDest -Algorithm SHA256).Hash.ToLowerInvariant() -eq $goodSha) "WP5: mismatched legacy file replaced when -ReplaceMismatched is set"
    } finally {
        Remove-Item -LiteralPath $wp5Dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 15. WP9: Low-RAM reranker disable, Get-MemoryBudget, and tier_status labels
$mbOk = Get-MemoryBudget -Modules @("core", "search") -WslMemoryGb 8 -SwapGb 4 -LowRamMode $false
Assert-True ($mbOk.status -eq "ok" -and (-not $mbOk.exceeds_vm)) "WP9: Get-MemoryBudget returns ok when sum fits in WSL VM"

$mbWarn = Get-MemoryBudget -Modules @("core", "rag", "search", "voice", "sandbox", "lan-https") -WslMemoryGb 8 -SwapGb 4 -LowRamMode $false
Assert-True ($mbWarn.status -eq "warn" -and $mbWarn.exceeds_vm -and (-not $mbWarn.exceeds_vm_plus_swap)) "WP9: Get-MemoryBudget warns when full stack exceeds 8GB VM"

$mbBlock = Get-MemoryBudget -Modules @("core", "rag", "search", "voice", "sandbox", "lan-https") -WslMemoryGb 2 -SwapGb 1 -LowRamMode $false
Assert-True ($mbBlock.status -eq "block" -and $mbBlock.exceeds_vm_plus_swap) "WP9: Get-MemoryBudget blocks when sum exceeds VM + swap"

$t3Tested = Get-RecommendedTier -HasNvidia $true -VramMiB 12288 -RamGiB 32 -ComputeCap 8.9 -CudaVersion 13.0
$t2Exp = Get-RecommendedTier -HasNvidia $true -VramMiB 8192 -RamGiB 16 -ComputeCap 8.9 -CudaVersion 13.0
Assert-True ($t3Tested.tier_status -eq "tested" -and $t2Exp.tier_status -eq "experimental") "WP9: only T3 (12GB VRAM, 32GB RAM) is marked tested; others are experimental"

$wp9Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_wp9_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $wp9Dir -Force | Out-Null
try {
    & $initPath -RootDir $wp9Dir -Modules "core,rag" -Tier "T3" -WslMemoryGb 4 -LowRamMode -SkipWslConfig -SkipState | Out-Null
    $wp9Env = Read-DotEnvFile -EnvPath (Join-Path $wp9Dir "docker\.env")
    Assert-True ($wp9Env["RAG_RERANKING_MODEL"] -eq "" -and $wp9Env["ENABLE_RAG_HYBRID_SEARCH"] -eq "False") "WP9: LOW_RAM_MODE writes empty RAG_RERANKING_MODEL and disables hybrid search"

    $budgetBlocked = $false
    try {
        & $initPath -RootDir $wp9Dir -Modules "core,rag,search,voice,sandbox,lan-https" -Tier "T3" -WslMemoryGb 1 -SkipWslConfig -SkipState | Out-Null
    } catch {
        $budgetBlocked = ($_.Exception.Message -like "*exceed WSL2 VM + swap*")
    }
    Assert-True $budgetBlocked "WP9: Init-StackConfig blocks when container limits exceed VM + swap without -ForceIncompatible"
} finally {
    Remove-Item -LiteralPath $wp9Dir -Recurse -Force -ErrorAction SilentlyContinue
}

# 16. WP10: Safe stop, .wslconfig.ai-stack-original preservation, restore, external container guard, -DryRun
$wp10Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_wp10_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path (Join-Path $wp10Dir "docker") -Force | Out-Null
try {
    $wp10Wsl = Join-Path $wp10Dir ".wslconfig"
    $origContent = "[wsl2]`nmemory=6GB`nuserCustom=yes`n"
    [System.IO.File]::WriteAllText($wp10Wsl, $origContent, [System.Text.UTF8Encoding]::new($false))

    # Two Init-StackConfig runs must keep .wslconfig.ai-stack-original equal to the very first file
    & $initPath -RootDir $wp10Dir -Modules "core,search" -Tier "T3" -WslMemoryGb 8 -WslConfigPath $wp10Wsl -SkipState | Out-Null
    & $initPath -RootDir $wp10Dir -Modules "core,search" -Tier "T3" -WslMemoryGb 10 -WslConfigPath $wp10Wsl -SkipState | Out-Null
    $origBak = "$wp10Wsl.ai-stack-original"
    Assert-True ((Test-Path -LiteralPath $origBak) -and ((Get-Content -LiteralPath $origBak -Raw) -eq $origContent)) "WP10: two Init-StackConfig runs preserve original .wslconfig.ai-stack-original"

    # -DryRun changes nothing
    & $uninstallPath -RootDir $wp10Dir -RestoreWslConfig -WslConfigPath $wp10Wsl -DryRun | Out-Null
    Assert-True ((Get-Content -LiteralPath $wp10Wsl -Raw) -match 'memory=10GB') "WP10: Uninstall -DryRun modifies nothing"

    # User edits .wslconfig -> -RestoreWslConfig leaves it alone and exits non-zero
    [System.IO.File]::AppendAllText($wp10Wsl, "extraUserSetting=1`n", [System.Text.UTF8Encoding]::new($false))
    $null = & powershell -NoProfile -ExecutionPolicy Bypass -File $uninstallPath -RootDir $wp10Dir -RestoreWslConfig -WslConfigPath $wp10Wsl 2>$null
    Assert-True ($LASTEXITCODE -ne 0 -and ((Get-Content -LiteralPath $wp10Wsl -Raw) -match 'extraUserSetting=1')) "WP10: -RestoreWslConfig leaves user-edited .wslconfig intact and exits non-zero"

    # Unedited .wslconfig -> -RestoreWslConfig restores original
    & $initPath -RootDir $wp10Dir -Modules "core,search" -Tier "T3" -WslMemoryGb 8 -WslConfigPath $wp10Wsl -SkipState | Out-Null
    & $uninstallPath -RootDir $wp10Dir -RestoreWslConfig -WslConfigPath $wp10Wsl | Out-Null
    Assert-True ((Get-Content -LiteralPath $wp10Wsl -Raw) -eq $origContent) "WP10: -RestoreWslConfig restores original .wslconfig when unedited"

    # Test-HasExternalDockerContainers from Stop-AI-Stack.ps1
    $stopPath = Join-Path $repoRoot "scripts\Stop-AI-Stack.ps1"
    $tokens = $null; $parseErrors = $null
    $stopAst = [System.Management.Automation.Language.Parser]::ParseFile($stopPath, [ref]$tokens, [ref]$parseErrors)
    foreach ($fn in $stopAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if ($fn.Name -eq "Test-HasExternalDockerContainers") { Invoke-Expression $fn.Extent.Text }
    }
    $extNone = @(Test-HasExternalDockerContainers -RunningContainers @("open-webui", "open-webui-searxng"))
    $extSome = @(Test-HasExternalDockerContainers -RunningContainers @("open-webui", "my-postgres-dev"))
    Assert-True ($extNone.Count -eq 0 -and $extSome.Count -eq 1 -and $extSome[0] -eq "my-postgres-dev") "WP10: Stop-AI-Stack detects non-stack Docker containers before stopping Docker Desktop"
} finally {
    Remove-Item -LiteralPath $wp10Dir -Recurse -Force -ErrorAction SilentlyContinue
}

# 17. WP13: Measure-Stack.ps1 summary stats, WarmRuns validation, and -DryRun
$measurePath = Join-Path $repoRoot "scripts\Measure-Stack.ps1"
if (Test-Path -LiteralPath $measurePath) {
    $tokens = $null; $parseErrors = $null
    $mAst = [System.Management.Automation.Language.Parser]::ParseFile($measurePath, [ref]$tokens, [ref]$parseErrors)
    foreach ($fn in $mAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if ($fn.Name -eq "Get-BenchmarkSummary") { Invoke-Expression $fn.Extent.Text }
    }
    $sumOdd = Get-BenchmarkSummary -Values @(10.0, 50.0, 30.0, 20.0, 40.0)
    Assert-True ($sumOdd.count -eq 5 -and $sumOdd.min -eq 10.0 -and $sumOdd.median -eq 30.0 -and $sumOdd.max -eq 50.0) "WP13: Get-BenchmarkSummary computes min/median/max accurately"

    $lowWarmFailed = $false
    try {
        & $measurePath -RootDir $repoRoot -WarmRuns 3 -DryRun | Out-Null
    } catch {
        $lowWarmFailed = $true
    }
    Assert-True $lowWarmFailed "WP13: Measure-Stack.ps1 rejects WarmRuns < 5"

    $dryOut = (& $measurePath -RootDir $repoRoot -WarmRuns 5 -DryRun) -join "`n"
    Assert-True ($dryOut -like '*"warm_runs":*5*') "WP13: Measure-Stack.ps1 -DryRun outputs structured JSON plan"
}

# --- Step 4 & Step 5 (Plan v2): atomic firewall replacement & narrow exe patterns ---
$fwTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_step4_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $fwTestRoot -Force | Out-Null
try {
    # 1. Narrow exe patterns exclude com.docker.backend.exe and uv\python
    $pats = @(Get-FirewallExePatterns -InstallRoot $fwTestRoot)
    Assert-True (-not ($pats | Where-Object { 'C:\Program Files\Docker\Docker\resources\com.docker.backend.exe' -like $_ })) "Step4: Docker backend rule pattern removed"
    Assert-True (-not ($pats | Where-Object { 'C:\Users\u\AppData\Roaming\uv\python\cpython-3.12\python.exe' -like $_ })) "Step4: uv python rule pattern removed"
    Assert-True ($null -ne ($pats | Where-Object { 'C:\Users\u\AppData\Local\Programs\Ollama\ollama.exe' -like $_ })) "Step4: ollama.exe still matched"
    Assert-True ($null -ne ($pats | Where-Object { (Join-Path $fwTestRoot 'ComfyUI-app\.venv\Scripts\python.exe') -like $_ })) "Step4: install-dir python.exe matched"

    # 2. Failure halfway through NewRuleFn rolls back ONLY new rules and keeps old rules intact
    $fwStore = [ordered]@{
        "old-ai-1" = [pscustomobject]@{ Name = "old-ai-1"; DisplayName = "AI-Stack: Old Block"; Direction = "Inbound"; Action = "Block"; Enabled = "True"; Program = "" }
        "old-ki-1" = [pscustomobject]@{ Name = "old-ki-1"; DisplayName = "KI-Setup: Legacy Rule"; Direction = "Inbound"; Action = "Block"; Enabled = "True"; Program = "" }
    }
    $script:fwNewCounter = 0
    $failHalfway = $false
    try {
        [void](Invoke-FirewallRuleSync `
            -InstallRoot $fwTestRoot `
            -RuleSpecs @(@{ DisplayName = "AI-Stack: New 1" }, @{ DisplayName = "AI-Stack: New 2" }) `
            -GetRulesFn { @($fwStore.Values) } `
            -GetAppFilterFn { param($r) $r.Program } `
            -DisableRuleFn { param($n) $fwStore[$n].Enabled = "False" } `
            -NewRuleFn {
                param($spec)
                $script:fwNewCounter++
                if ($script:fwNewCounter -eq 2) { throw "Simulated firewall error" }
                $id = "new-$script:fwNewCounter"
                $obj = [pscustomobject]@{ Name = $id; DisplayName = $spec.DisplayName; Direction = "Inbound"; Action = "Block"; Enabled = "True"; Program = "" }
                $fwStore[$id] = $obj
                return $obj
            } `
            -RemoveRuleFn { param($n) $fwStore.Remove($n) })
    } catch {
        $failHalfway = $true
    }
    Assert-True $failHalfway "Step4: halfway NewRule failure throws"
    Assert-True ($fwStore.Contains("old-ai-1") -and $fwStore.Contains("old-ki-1")) "Step4: old AI-Stack and legacy KI-Setup rules preserved on rollback"
    Assert-True (-not $fwStore.Contains("new-1")) "Step4: partially created new rule rolled back"

    # 3. Full success removes old/legacy rules, keeps Docker & uv python allow rules enabled, disables Ollama & install-dir, and appends JSON
    $fwStore["allow-docker"] = [pscustomobject]@{ Name = "allow-docker"; DisplayName = "Docker Desktop"; Direction = "Inbound"; Action = "Allow"; Enabled = "True"; Program = 'C:\Program Files\Docker\Docker\resources\com.docker.backend.exe' }
    $fwStore["allow-uv"] = [pscustomobject]@{ Name = "allow-uv"; DisplayName = "Python"; Direction = "Inbound"; Action = "Allow"; Enabled = "True"; Program = 'C:\Users\u\AppData\Roaming\uv\python\cpython-3.12\python.exe' }
    $fwStore["allow-ollama"] = [pscustomobject]@{ Name = "allow-ollama"; DisplayName = "ollama.exe"; Direction = "Inbound"; Action = "Allow"; Enabled = "True"; Program = 'C:\Users\u\AppData\Local\Programs\Ollama\ollama.exe' }
    $fwStore["allow-comfy"] = [pscustomobject]@{ Name = "allow-comfy"; DisplayName = "comfy python"; Direction = "Inbound"; Action = "Allow"; Enabled = "True"; Program = (Join-Path $fwTestRoot 'ComfyUI-app\.venv\Scripts\python.exe') }
    $recFile = Join-Path $fwTestRoot "state\disabled-firewall-rules.json"
    New-Item -ItemType Directory -Path (Split-Path -Parent $recFile) -Force | Out-Null
    Write-Utf8NoBomLf -Path $recFile -Content '{"schema_version":1,"rules":[{"name":"prev-rule","display_name":"Previous","program":"C:\\ollama.exe","disabled_at":"2026-01-01T00:00:00Z"}]}'
    $script:fwNewCounter = 0
    $syncOk = Invoke-FirewallRuleSync `
        -InstallRoot $fwTestRoot `
        -RuleSpecs @(@{ DisplayName = "AI-Stack: Final 1" }, @{ DisplayName = "AI-Stack: Final 2" }) `
        -DisabledRecordPath $recFile `
        -GetRulesFn { @($fwStore.Values) } `
        -GetAppFilterFn { param($r) $r.Program } `
        -DisableRuleFn { param($n) $fwStore[$n].Enabled = "False" } `
        -NewRuleFn {
            param($spec)
            $script:fwNewCounter++
            $id = "final-$script:fwNewCounter"
            $obj = [pscustomobject]@{ Name = $id; DisplayName = $spec.DisplayName; Direction = "Inbound"; Action = "Block"; Enabled = "True"; Program = "" }
            $fwStore[$id] = $obj
            return $obj
        } `
        -RemoveRuleFn { param($n) $fwStore.Remove($n) }
    Assert-True ($syncOk.CreatedCount -eq 2 -and (-not $fwStore.Contains("old-ai-1")) -and (-not $fwStore.Contains("old-ki-1"))) "Step4: old rules removed only after all new rules succeed"
    Assert-True ($fwStore["allow-docker"].Enabled -eq "True") "Step4: Docker backend allow rule untouched"
    Assert-True ($fwStore["allow-uv"].Enabled -eq "True") "Step4: uv python allow rule untouched"
    Assert-True ($fwStore["allow-ollama"].Enabled -eq "False" -and $fwStore["allow-comfy"].Enabled -eq "False") "Step4: Ollama and install-dir allow rules disabled"
    $recJson = Get-Content -LiteralPath $recFile -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-True (@($recJson.rules | Where-Object { $_.name -eq "prev-rule" }).Count -eq 1 -and @($recJson.rules).Count -eq 3) "Step4: disabled-firewall-rules.json appends instead of overwriting"

    # 4. Step 5: verify fails (exit 1) rather than warns on unpinned vEthernet rules
    $setupTxt = Get-Content -LiteralPath (Join-Path $repoRoot "scripts\Setup-AI-Workstation.ps1") -Raw -Encoding UTF8
    Assert-True ($setupTxt -match "pinned=False.*-and \`$hasVethNow[\s\S]{0,400}exit 1") "Step5: -Phase verify exits 1 on unpinned vEthernet rules"
} finally {
    Remove-Item -LiteralPath $fwTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Step 11 & Step 12 (Plan v2): online SQLite backup & managed config file preservation ---
$bakTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_step11_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path (Join-Path $bakTestRoot "docker\data"), (Join-Path $bakTestRoot "llama-server"), (Join-Path $bakTestRoot "docker\searxng") -Force | Out-Null
try {
    $pyExe = Join-Path $repoRoot ".venv\Scripts\python.exe"
    if (-not (Test-Path -LiteralPath $pyExe)) { $pyExe = Find-LocalPythonExe -RootDir $repoRoot }

    # 1. Online SQLite backup while database is actively written by a background writer process
    $liveDb = Join-Path $bakTestRoot "docker\data\webui.db"
    Write-Utf8NoBomLf -Path (Join-Path $bakTestRoot "docker\.env") -Content "WEBUI_SECRET_KEY=abc`n"
    Write-Utf8NoBomLf -Path (Join-Path $bakTestRoot "stack.config.json") -Content "{}`n"
    $stopFlag = Join-Path $bakTestRoot "stop.flag"
    $readyFlag = Join-Path $bakTestRoot "ready.flag"
    $initPy = "import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); c.execute('PRAGMA journal_mode=WAL'); c.execute('CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)'); c.execute('INSERT INTO t (v) VALUES (?)', ('init',)); c.commit(); c.close()"
    & $pyExe -c $initPy $liveDb
    if ($LASTEXITCODE -ne 0) { throw "Step11 init sqlite failed" }
    $writerCode = "import os, sqlite3, sys, time; db, ready, stop = sys.argv[1:4]; c=sqlite3.connect(db, timeout=10); open(ready,'w').write('ok'); i=0`nwhile not os.path.exists(stop):`n c.execute('INSERT INTO t (v) VALUES (?)', (f'row-{i}',)); c.commit(); i+=1; time.sleep(0.01)`nc.close()"
    $writerScript = Join-Path $bakTestRoot "writer.py"
    Write-Utf8NoBomLf -Path $writerScript -Content ($writerCode + "`n")
    $writerProc = Start-Process -FilePath $pyExe -ArgumentList @($writerScript, $liveDb, $readyFlag, $stopFlag) -PassThru -WindowStyle Hidden
    try {
        for ($wi = 0; $wi -lt 40 -and -not (Test-Path -LiteralPath $readyFlag); $wi++) { Start-Sleep -Milliseconds 50 }
        Start-Sleep -Milliseconds 150
        $bakRes = Backup-StackState -RootDir $bakTestRoot -DbPath $liveDb -PythonExe $pyExe -KeepCount 5 -Timestamp "20270101-120001"
        Assert-True ($bakRes.db_backed_up -eq $true) "Step11: Backup-StackState backed up active SQLite DB"
        $copiedDb = Join-Path $bakRes.backup_dir "webui.db"
        $chkPy = "import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute('PRAGMA integrity_check').fetchone()[0] + '|' + str(c.execute('SELECT COUNT(*) FROM t').fetchone()[0])); c.close()"
        $chkOut = (& $pyExe -c $chkPy $copiedDb).Trim()
        Assert-True ($chkOut -match '^ok\|([1-9]\d*)$') "Step11: backed-up SQLite DB passes PRAGMA integrity_check with live rows ($chkOut)"
    } finally {
        Write-Utf8NoBomLf -Path $stopFlag -Content "stop`n"
        if ($writerProc -and -not $writerProc.HasExited) { $writerProc.WaitForExit(5000) | Out-Null }
        if ($writerProc -and -not $writerProc.HasExited) { Stop-Process -Id $writerProc.Id -Force -ErrorAction SilentlyContinue }
    }

    # Retention keeps newest 5
    foreach ($ts in @("20270101-120002", "20270101-120003", "20270101-120004", "20270101-120005", "20270101-120006")) {
        [void](Backup-StackState -RootDir $bakTestRoot -DbPath $liveDb -PythonExe $pyExe -KeepCount 5 -Timestamp $ts)
    }
    $keptBackups = @(Get-ChildItem -LiteralPath (Join-Path $bakTestRoot "backups") -Directory | Sort-Object Name)
    Assert-True ($keptBackups.Count -eq 5 -and $keptBackups[0].Name -eq "20270101-120002") "Step11: Backup-StackState retains newest 5 backups"

    # 2. Step 12: Write-ManagedConfigFile handles all 3 cases (no record -> .before-1.5.0, unchanged -> regen, user-edited -> .new)
    $mFile = Join-Path $bakTestRoot "docker\Caddyfile"
    Write-Utf8NoBomLf -Path $mFile -Content "old v1.4.1 content`n"
    $a1 = Write-ManagedConfigFile -RootDir $bakTestRoot -Path $mFile -Content "v1.5.0 content`n"
    Assert-True ($a1 -eq "backed_up_and_written" -and (Test-Path -LiteralPath "$mFile.before-1.5.0")) "Step12: unrecorded existing file saved as .before-1.5.0"

    $a2 = Write-ManagedConfigFile -RootDir $bakTestRoot -Path $mFile -Content "v1.5.0 content v2`n"
    Assert-True ($a2 -eq "regenerated" -and (Get-Content -LiteralPath $mFile -Raw) -eq "v1.5.0 content v2`n") "Step12: unmodified generated file regenerated"

    Write-Utf8NoBomLf -Path $mFile -Content "user custom edit`n"
    $a3 = Write-ManagedConfigFile -RootDir $bakTestRoot -Path $mFile -Content "v1.5.0 content v3`n"
    Assert-True ($a3 -eq "kept_user_edit" -and (Get-Content -LiteralPath $mFile -Raw) -eq "user custom edit`n" -and (Test-Path -LiteralPath "$mFile.new")) "Step12: user-edited file preserved and new version written to .new"

    # 3. Step 12: Init-StackConfig preserves custom WORKSPACE_DIR across two runs
    $envTestRoot = Join-Path $bakTestRoot "env_keep"
    New-Item -ItemType Directory -Path (Join-Path $envTestRoot "docker") -Force | Out-Null
    Write-Utf8NoBomLf -Path (Join-Path $envTestRoot "docker\.env") -Content "WEBUI_SECRET_KEY=0123456789abcdef0123456789abcdef`nWORKSPACE_DIR=C:\CustomWorkspace`nMY_CUSTOM_FLAG=yes`n"
    & (Join-Path $repoRoot "scripts\Init-StackConfig.ps1") -RootDir $envTestRoot -Modules core,search -Tier T3 -SkipWslConfig -SkipState -SkipAutoProbe | Out-Null
    & (Join-Path $repoRoot "scripts\Init-StackConfig.ps1") -RootDir $envTestRoot -Modules core,search -Tier T3 -SkipWslConfig -SkipState -SkipAutoProbe | Out-Null
    $envAfter = Get-Content -LiteralPath (Join-Path $envTestRoot "docker\.env") -Raw -Encoding UTF8
    Assert-True ($envAfter -match '# User settings' -and $envAfter -match 'WORKSPACE_DIR=C:\\CustomWorkspace' -and $envAfter -match 'MY_CUSTOM_FLAG=yes') "Step12: custom WORKSPACE_DIR and user vars survive two Init-StackConfig runs"
} finally {
    Remove-Item -LiteralPath $bakTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Step 16 & Step 17 (Plan v2): .dockerignore, build context hashing, git pin sync, llama-server rollback ---
$s16Root = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_step16_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path (Join-Path $s16Root "ctx"), (Join-Path $s16Root "llama"), (Join-Path $s16Root "staging"), (Join-Path $s16Root "repo") -Force | Out-Null
try {
    # .dockerignore excludes models/ in tts-router
    $diPath = Join-Path $repoRoot "docker\tts-router\.dockerignore"
    Assert-True ((Test-Path -LiteralPath $diPath) -and ((Get-Content -LiteralPath $diPath -Raw) -match 'models/')) "Step16: docker/tts-router/.dockerignore excludes models/"
    Assert-True (Test-Path -LiteralPath (Join-Path $repoRoot "docker\mcp-tools\.dockerignore")) "Step16: docker/mcp-tools/.dockerignore exists"
    Assert-True (Test-Path -LiteralPath (Join-Path $repoRoot "docker\jupyter\.dockerignore")) "Step16: docker/jupyter/.dockerignore exists"

    # Changed app.py changes context hash; unchanged keeps same hash
    $ctx = Join-Path $s16Root "ctx"
    Write-Utf8NoBomLf -Path (Join-Path $ctx "Dockerfile") -Content "FROM python:3.12`n"
    Write-Utf8NoBomLf -Path (Join-Path $ctx "app.py") -Content "print('v1')`n"
    Write-Utf8NoBomLf -Path (Join-Path $ctx "requirements.txt") -Content "fastapi==0.170.9`n"
    $h1 = Get-BuildContextHash -ContextDir $ctx
    $h1b = Get-BuildContextHash -ContextDir $ctx
    Write-Utf8NoBomLf -Path (Join-Path $ctx "app.py") -Content "print('v2')`n"
    $h2 = Get-BuildContextHash -ContextDir $ctx
    Assert-True ($h1 -and $h1 -eq $h1b -and $h1 -ne $h2) "Step16: Get-BuildContextHash deterministic and reacts to app.py changes"

    # Get-RepoStackVersion reads pyproject.toml
    Assert-True ((Get-RepoStackVersion -RootDir $repoRoot) -eq "1.5.0") "Step17: Get-RepoStackVersion returns 1.5.0"

    # Sync-PinnedGitRepo updates clean repo and skips dirty repo
    $rDir = Join-Path $s16Root "repo"
    $prevGitEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & git -C $rDir init -b main 2>$null | Out-Null
        & git -C $rDir config core.autocrlf false 2>$null | Out-Null
        & git -C $rDir config user.email "test@example.local" 2>$null | Out-Null
        & git -C $rDir config user.name "Test" 2>$null | Out-Null
        Write-Utf8NoBomLf -Path (Join-Path $rDir "f.txt") -Content "c1`n"
        & git -C $rDir add f.txt 2>$null | Out-Null
        & git -C $rDir commit -m "c1" 2>$null | Out-Null
        $c1 = ((& git -C $rDir rev-parse HEAD 2>$null) -join "").Trim()
        Write-Utf8NoBomLf -Path (Join-Path $rDir "f.txt") -Content "c2`n"
        & git -C $rDir add f.txt 2>$null | Out-Null
        & git -C $rDir commit -m "c2" 2>$null | Out-Null
        $c2 = ((& git -C $rDir rev-parse HEAD 2>$null) -join "").Trim()
    } finally {
        $ErrorActionPreference = $prevGitEap
    }

    $resClean = Sync-PinnedGitRepo -RepoDir $rDir -TargetCommit $c1 -NoFetch
    Assert-True ($resClean.Updated -eq $true -and $resClean.Head -eq $c1) "Step17: Sync-PinnedGitRepo updates clean repo to pinned commit"

    Write-Utf8NoBomLf -Path (Join-Path $rDir "f.txt") -Content "local dirty edit`n"
    $resDirty = Sync-PinnedGitRepo -RepoDir $rDir -TargetCommit $c2 -NoFetch
    Assert-True ($resDirty.SkippedDirty -eq $true -and $resDirty.Head -eq $c1) "Step17: Sync-PinnedGitRepo skips repo with local changes"

    # Update-PinnedLlamaServer swaps on healthy check and rolls back on failure
    $lDir = Join-Path $s16Root "llama"
    $stDir = Join-Path $s16Root "staging"
    Write-Utf8NoBomLf -Path (Join-Path $lDir "llama-server.exe") -Content "old-bin"
    Write-Utf8NoBomLf -Path (Join-Path $lDir "presets.ini") -Content "keep-presets"
    Write-Utf8NoBomLf -Path (Join-Path $stDir "llama-server.exe") -Content "new-bin"

    $rbRes = Update-PinnedLlamaServer -LlamaDir $lDir -StagingDir $stDir -HealthCheckFn { $false }
    Assert-True ($rbRes.RolledBack -eq $true -and ((Get-Content -LiteralPath (Join-Path $lDir "llama-server.exe") -Raw).Trim() -eq "old-bin")) "Step17: Update-PinnedLlamaServer rolls back on failed health check"
    Assert-True ((Get-Content -LiteralPath (Join-Path $lDir "presets.ini") -Raw).Trim() -eq "keep-presets") "Step17: Update-PinnedLlamaServer preserves presets.ini"

    $okRes = Update-PinnedLlamaServer -LlamaDir $lDir -StagingDir $stDir -HealthCheckFn { $true }
    Assert-True ($okRes.Swapped -eq $true -and ((Get-Content -LiteralPath (Join-Path $lDir "llama-server.exe") -Raw).Trim() -eq "new-bin") -and (Test-Path -LiteralPath (Join-Path $okRes.PrevDir "llama-server.exe"))) "Step17: Update-PinnedLlamaServer swaps and retains .prev on healthy check"

    # -Phase upgrade refuses without -Approved
    $null = & powershell -NoProfile -ExecutionPolicy Bypass -File $setupPath -Phase upgrade -RootDir $repoRoot 2>$null
    Assert-True ($LASTEXITCODE -eq 2) "Step17: Setup-AI-Workstation -Phase upgrade requires -Approved (exit 2)"
} finally {
    Remove-Item -LiteralPath $s16Root -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Steps 18, 19, 20, 23, 24 (Plan v2): exact Ollama tag, air-gap PY_OK, LAN IP drift, fit-filtered CHAT_MODELS, memory budgets, tier status ---
$s18Root = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_step18_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $s18Root -Force | Out-Null
try {
    # Step 18: Test-OllamaTagPresent exact column-1 match (qwen3.5:9b must NOT match qwen3.5:9b-64k)
    $tScriptTxt = Get-Content -LiteralPath (Join-Path $repoRoot "scripts\Test-AI-Stack.ps1") -Raw -Encoding UTF8
    Assert-True ($tScriptTxt -match 'function Test-OllamaTagPresent') "Step18: Test-AI-Stack.ps1 defines Test-OllamaTagPresent"
    Assert-True ($tScriptTxt -match 'PY_OK') "Step18: Test-InternalContainerIsolation verifies Python runs before checking blocked network"
    Assert-True ($tScriptTxt -match '1\.1\.1\.1') "Step18: Test-InternalContainerIsolation checks fixed public IP 1.1.1.1"
    Assert-True ($tScriptTxt -match 'Test-BackendFirewallRules') "Step18: Test-AI-Stack.ps1 checks all 3 backend ports via Test-BackendFirewallRules"

    $fnMatch = [regex]::Match($tScriptTxt, '(?s)function Test-OllamaTagPresent\s*\{.*?\n\}')
    if ($fnMatch.Success) {
        Invoke-Expression $fnMatch.Value
        $fakeOl = "NAME                 ID              SIZE      MODIFIED`nqwen3.5:9b-64k       abc123          6.1 GB    1 day ago`nbge-m3:latest        def456          1.2 GB    1 day ago"
        Assert-True (-not (Test-OllamaTagPresent -OllamaListOutput $fakeOl -ExpectedTag "qwen3.5:9b")) "Step18: qwen3.5:9b does NOT falsely match qwen3.5:9b-64k"
        Assert-True (Test-OllamaTagPresent -OllamaListOutput $fakeOl -ExpectedTag "qwen3.5:9b-64k") "Step18: qwen3.5:9b-64k matches exact tag"
        Assert-True (Test-OllamaTagPresent -OllamaListOutput $fakeOl -ExpectedTag "bge-m3") "Step18: bge-m3 normalizes to bge-m3:latest"
    }

    # Step 18: Start-AI-Stack explicit exit summary
    $startTxt = Get-Content -LiteralPath (Join-Path $repoRoot "scripts\Start-AI-Stack.ps1") -Raw -Encoding UTF8
    Assert-True ($startTxt -match '\$startFailures\s*=\s*New-Object' -and $startTxt -match 'exit 1' -and $startTxt -match 'exit 0') "Step18: Start-AI-Stack.ps1 aggregates failures and returns explicit exit code"

    # Step 19: Setup-AI-Workstation stops on LAN IP drift when lan-https enabled
    $driftRoot = Join-Path $s18Root "drift"
    New-Item -ItemType Directory -Path $driftRoot -Force | Out-Null
    Write-Utf8NoBomLf -Path (Join-Path $driftRoot "stack.config.json") -Content '{"lan_enabled":true,"lan_ip":"192.168.1.100","lan_subnet":"192.168.1.0/24","webui_port":3000}'
    $driftProbe = Join-Path $s18Root "drift_probe.json"
    Write-Utf8NoBomLf -Path $driftProbe -Content '{"gpu":{"nvidia":{"present":true,"vram_total_mib":12282}},"ram":{"total_gib":32},"network":{"ip":"10.0.0.50","subnet_cidr":"10.0.0.0/24"},"recommendation":{"tier":"T3","recommended_modules":["core","lan-https"]}}'
    $driftOut = (& powershell -NoProfile -ExecutionPolicy Bypass -File $setupPath -Phase apply -RootDir $driftRoot -ProbeJson $driftProbe -Approved 2>&1 | Out-String)
    Assert-True ($LASTEXITCODE -eq 1 -and $driftOut -match 'Network changed' -and $driftOut -match '-RefreshFromProbe') "Step19: Setup-AI-Workstation stops and explains options on LAN IP drift"

    # Step 20: Init-StackConfig filters T5 chat_models on 24GB GPU + 16GB RAM (must drop gemma4:26b) and writes CHAT_MODELS to .env
    $fitRoot = Join-Path $s18Root "fit_t5"
    New-Item -ItemType Directory -Path $fitRoot -Force | Out-Null
    $fitProbe = Join-Path $s18Root "fit_probe.json"
    Write-Utf8NoBomLf -Path $fitProbe -Content '{"gpu":{"nvidia":{"present":true,"vram_total_mib":24576,"compute_cap":8.9}},"ram":{"total_gib":16},"recommendation":{"tier":"T5","recommended_modules":["core","search"],"ollama_embed_model":"bge-m3:latest"}}'
    & (Join-Path $repoRoot "scripts\Init-StackConfig.ps1") -RootDir $fitRoot -ProbeJson $fitProbe -Modules core,search -SkipWslConfig -SkipState -SkipAutoProbe | Out-Null
    $fitCfg = Get-Content -LiteralPath (Join-Path $fitRoot "stack.config.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $fitEnv = Read-DotEnvFile -EnvPath (Join-Path $fitRoot "docker\.env")
    Assert-True ((@($fitCfg.chat_models) -notcontains "gemma4:26b") -and ($fitEnv.ContainsKey("CHAT_MODELS")) -and ($fitEnv["CHAT_MODELS"] -notmatch "gemma4:26b")) "Step20: T5 24GB GPU + 16GB RAM filters out gemma4:26b and writes CHAT_MODELS to .env"

    # Step 23: Memory budgets for 16, 24, and 32 GB hosts with all modules
    $allMods = @("core", "rag", "search", "heavy-llm", "voice", "media", "sandbox", "lan-https")
    $mb16 = Get-MemoryBudget -Modules $allMods -WslMemoryGb 4 -SwapGb 4 -LowRamMode $true
    $mb24 = Get-MemoryBudget -Modules $allMods -WslMemoryGb 6 -SwapGb 4 -LowRamMode $false
    $mb32 = Get-MemoryBudget -Modules $allMods -WslMemoryGb 8 -SwapGb 4 -LowRamMode $false
    Assert-True ($mb16.exceeds_vm -eq $true -and $mb24.exceeds_vm -eq $true -and $mb32.exceeds_vm -eq $true) "Step23: Get-MemoryBudget reports exceeds_vm accurately for 16/24/32 GB full stack"

    # Step 24: -Phase plan output displays tested / experimental tier status
    $p32Probe = Join-Path $s18Root "p32.json"
    Write-Utf8NoBomLf -Path $p32Probe -Content '{"cpu":{"wmi_available":true},"gpu":{"nvidia":{"present":true,"vram_total_mib":12282,"compute_cap":8.9}},"ram":{"total_gib":32},"tools":{"wsl":{"wsl_enabled":true}},"occupied_ports":{},"network":{"interface":"Ethernet","network_category":"Private"},"recommendation":{"tier":"T3","tier_status":"tested","recommended_modules":["core","search"],"blocked_modules":{}}}'
    $p32Text = (& powershell -NoProfile -ExecutionPolicy Bypass -File $setupPath -Phase plan -RootDir $repoRoot -ProbeJson $p32Probe | Out-String)
    Assert-True ($p32Text -match 'T3 \(tested\)') "Step24: -Phase plan displays (tested) for T3 12GB/32GB"
    $p8Probe = Join-Path $s18Root "p8.json"
    Write-Utf8NoBomLf -Path $p8Probe -Content '{"cpu":{"wmi_available":true},"gpu":{"nvidia":{"present":true,"vram_total_mib":8188,"compute_cap":8.9}},"ram":{"total_gib":16},"tools":{"wsl":{"wsl_enabled":true}},"occupied_ports":{},"network":{"interface":"Ethernet","network_category":"Private"},"recommendation":{"tier":"T2","tier_status":"experimental","recommended_modules":["core","search"],"blocked_modules":{}}}'
    $p8Text = (& powershell -NoProfile -ExecutionPolicy Bypass -File $setupPath -Phase plan -RootDir $repoRoot -ProbeJson $p8Probe | Out-String)
    Assert-True ($p8Text -match 'T2 \(experimental\)') "Step24: -Phase plan displays (experimental) for T2"

    # Audit #2: -Phase upgrade also stops on LAN IP drift without -RefreshFromProbe
    $driftUpgradeOut = (& powershell -NoProfile -ExecutionPolicy Bypass -File $setupPath -Phase upgrade -RootDir $driftRoot -ProbeJson $driftProbe -Approved 2>&1 | Out-String)
    Assert-True ($LASTEXITCODE -eq 1 -and $driftUpgradeOut -match 'Network changed' -and $driftUpgradeOut -match '-RefreshFromProbe') "Audit#2: Setup-AI-Workstation -Phase upgrade stops on LAN IP drift"

    # Audit #1 & #5: Sync-LocalDockerImages passes ComposeEnv, hashes context, skips unchanged, and keeps old hash on build failure
    $syncRoot = Join-Path $s18Root "sync_images"
    $ttsCtx = Join-Path $syncRoot "docker\tts-router"
    New-Item -ItemType Directory -Path $ttsCtx -Force | Out-Null
    Write-Utf8NoBomLf -Path (Join-Path $ttsCtx "Dockerfile") -Content "FROM python:3.12`n"
    Write-Utf8NoBomLf -Path (Join-Path $ttsCtx "app.py") -Content "print('v1')`n"
    $script:syncCalls = @()
    $script:syncSeenEnv = $null
    $res1 = Sync-LocalDockerImages `
        -DockerDir (Join-Path $syncRoot "docker") `
        -ActiveProfiles @("voice") `
        -ComposeEnv @{ WEBUI_SECRET_KEY = "test-secret-123" } `
        -InspectImageFn { param($img) $true } `
        -BuildServiceFn {
            param($svc, $cEnv)
            $script:syncCalls += $svc
            $script:syncSeenEnv = $cEnv["WEBUI_SECRET_KEY"]
            return 0
        }
    Assert-True ($res1.Failures.Count -eq 0 -and ($res1.BuiltServices -contains "tts-router") -and $script:syncSeenEnv -eq "test-secret-123") "Audit#1/#5: Sync-LocalDockerImages builds changed context with ComposeEnv active"

    # Unchanged context skips rebuild
    $script:syncCalls = @()
    $res2 = Sync-LocalDockerImages `
        -DockerDir (Join-Path $syncRoot "docker") `
        -ActiveProfiles @("voice") `
        -ComposeEnv @{ WEBUI_SECRET_KEY = "test-secret-123" } `
        -InspectImageFn { param($img) $true } `
        -BuildServiceFn { param($svc, $cEnv) $script:syncCalls += $svc; return 0 }
    Assert-True ($script:syncCalls.Count -eq 0 -and $res2.BuiltServices.Count -eq 0 -and $res2.Failures.Count -eq 0) "Audit#5: Sync-LocalDockerImages skips unchanged context"

    # Changed context with failed build returns failure and preserves previous .last_build_hash
    $hashFile = Join-Path $syncRoot "docker\.last_build_hash"
    $prevHash = (Get-Content -LiteralPath $hashFile -Raw | ConvertFrom-Json).'tts-router'
    Write-Utf8NoBomLf -Path (Join-Path $ttsCtx "app.py") -Content "print('v2-broken')`n"
    $res3 = Sync-LocalDockerImages `
        -DockerDir (Join-Path $syncRoot "docker") `
        -ActiveProfiles @("voice") `
        -ComposeEnv @{ WEBUI_SECRET_KEY = "test-secret-123" } `
        -InspectImageFn { param($img) $true } `
        -BuildServiceFn { param($svc, $cEnv) return 1 }
    $afterHash = (Get-Content -LiteralPath $hashFile -Raw | ConvertFrom-Json).'tts-router'
    Assert-True ($res3.Failures.Count -gt 0 -and $afterHash -eq $prevHash) "Audit#5: Sync-LocalDockerImages reports build failure without overwriting .last_build_hash"

    # Audit #6: Get-ExpectedStackContainers single source of truth
    $coreOnly = @(Get-ExpectedStackContainers -Modules @("core"))
    $fullStack = @(Get-ExpectedStackContainers -IncludeLegacy)
    Assert-True ($coreOnly.Count -eq 1 -and $coreOnly[0] -eq "open-webui" -and ($fullStack -contains "open-webui-caddy") -and ($fullStack -contains "open-webui-mcp-tools")) "Audit#6: Get-ExpectedStackContainers returns expected core and full/legacy container lists"
} finally {
    Remove-Item -LiteralPath $s18Root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures.Count -gt 0) {
    Write-Host "`nPowerShell tests FAILED ($($failures.Count) failure(s))." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll PowerShell tests passed." -ForegroundColor Cyan
exit 0
