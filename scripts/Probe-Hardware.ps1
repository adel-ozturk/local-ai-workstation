<#
.SYNOPSIS
    Read-only hardware, OS, GPU, RAM, disk, network, and prerequisite probe for local-ai-workstation.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Probe-Hardware.ps1 -Json
#>
[CmdletBinding()]
param(
    [switch]$Json,
    [string]$OutFile = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

function Try-ParseInt([string]$Raw, [int]$Default = 0) {
    $out = 0
    if ($Raw -and [int]::TryParse($Raw.Trim(), [ref]$out)) { return $out }
    return $Default
}

function Try-ParseDouble([string]$Raw, [double]$Default = 0.0) {
    $out = 0.0
    if ($Raw -and [double]::TryParse($Raw.Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$out)) {
        return $out
    }
    return $Default
}

function Get-ThreadSizing {
    param(
        [int]$PhysicalCores = 6
    )
    $cores = [math]::Max(2, $PhysicalCores)
    $reranker = [math]::Min(6, [math]::Max(2, [int][math]::Floor($cores * 0.6)))
    $whisper = [math]::Min(6, [math]::Max(2, [int][math]::Floor($cores * 0.6)))
    $docling = [math]::Min(4, [math]::Max(2, [int][math]::Floor($cores * 0.4)))
    $piper = [math]::Min(4, [math]::Max(2, [int][math]::Floor($cores * 0.4)))
    return @{
        reranker = $reranker
        whisper  = $whisper
        docling  = $docling
        piper    = $piper
    }
}

function Get-RecommendedTier {
    param(
        [int]$VramMiB = 0,
        [int]$UsedVramMiB = 0,
        [int]$RamGiB = 16,
        [bool]$HasIGpu = $false,
        [double]$ComputeCap = 0.0,
        [bool]$HasNvidia = $false,
        [double]$CudaVersion = 0.0,
        [int]$PhysicalCores = 6
    )

    $threads = Get-ThreadSizing -PhysicalCores $PhysicalCores
    $baselineOverhead = if ($HasIGpu) { 350 } else { 1050 }
    $effectiveVram = if ($HasNvidia -and $VramMiB -gt 0) {
        [math]::Max(0, $VramMiB - [math]::Max($UsedVramMiB + 256, $baselineOverhead))
    } else {
        0
    }

    $lowRam = ($RamGiB -lt 24)
    $wslMemGb = if ($RamGiB -lt 16) { 3 } elseif ($RamGiB -lt 24) { 4 } elseif ($RamGiB -lt 48) { 8 } else { 10 }

    $useSage = ($HasNvidia -and $ComputeCap -ge 8.0)
    $cudaIndex = if ($CudaVersion -ge 13.0) {
        "https://download.pytorch.org/whl/cu130"
    } elseif ($CudaVersion -ge 12.8) {
        "https://download.pytorch.org/whl/cu128"
    } elseif ($CudaVersion -ge 12.4) {
        "https://download.pytorch.org/whl/cu126"
    } else {
        ""
    }

    $blocked = @{}
    $tier = "T0"
    $chatModel = "qwen3:4b"
    $embedModel = "nomic-embed-text:latest"
    $ctxLen = 4096
    $maxLoaded = 1
    $voiceModel = ""
    $pipelines = @()
    $comfyFlags = ""
    $recModules = @("core", "search")

    if (-not $HasNvidia -or $VramMiB -lt 5500) {
        $tier = "T0"
        $blocked["heavy-llm"] = "Requires an NVIDIA CUDA GPU (12 GB+ VRAM recommended)."
        $blocked["media"] = "ComfyUI CUDA pipelines require an NVIDIA GPU with at least 8 GB VRAM."
    } elseif ($VramMiB -lt 7500) {
        $tier = "T1"
        $chatModel = "qwen3.5:4b"
        $embedModel = "qwen3-embedding:0.6b"
        $ctxLen = 8192
        $maxLoaded = 1
        $voiceModel = "gemma4-voice:e2b"
        $recModules = @("core", "search", "rag", "voice")
        $blocked["heavy-llm"] = "6 GB VRAM is below the 12 GB minimum for llama-server 35B MoE."
        $blocked["media"] = "6 GB VRAM is below the 8 GB minimum for the included ComfyUI workflows."
    } elseif ($VramMiB -lt 11000) {
        $tier = "T2"
        $chatModel = "gemma4:e4b"
        $embedModel = "bge-m3:latest"
        $ctxLen = 8192
        $maxLoaded = if ($effectiveVram -ge 7600) { 2 } else { 1 }
        $voiceModel = "gemma4-voice:e4b"
        $pipelines = @("z-image-gguf", "chroma")
        $sageFlag = if ($useSage) { "--use-sage-attention " } else { "" }
        $comfyFlags = "--listen 0.0.0.0 --port 8188 --lowvram --reserve-vram 0.6 ${sageFlag}--preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
        $recModules = @("core", "rag", "search", "voice", "media")
        $blocked["heavy-llm"] = "8 GB VRAM cannot hold qwen4-35b-a3b without OOM; requires 12 GB+ VRAM and 32 GB+ RAM."
    } elseif ($VramMiB -lt 15000) {
        $tier = "T3"
        $chatModel = "gemma4:12b"
        $embedModel = "bge-m3:latest"
        $ctxLen = 16384
        $maxLoaded = 2
        $voiceModel = "gemma4-voice:e4b"
        $sageFlag = if ($useSage) { "--use-sage-attention " } else { "" }
        $comfyFlags = "--listen 0.0.0.0 --port 8188 --reserve-vram 0.4 ${sageFlag}--preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
        if ($RamGiB -ge 32) {
            $pipelines = @("z-image", "chroma", "qwen-edit", "wan-video")
            $recModules = @("core", "rag", "search", "heavy-llm", "voice", "media", "sandbox")
        } else {
            $pipelines = @("z-image-gguf", "chroma")
            $recModules = @("core", "rag", "search", "voice", "media")
            $blocked["heavy-llm"] = "qwen4-35b-a3b CPU MoE + Engram requires 32 GB+ system RAM."
        }
        if ($ComputeCap -gt 0 -and $ComputeCap -lt 8.0) {
            $pipelines = @($pipelines | ForEach-Object { if ($_ -eq "z-image") { "z-image-gguf" } else { $_ } } | Select-Object -Unique)
        }
    } elseif ($VramMiB -lt 22000) {
        $tier = "T4"
        $chatModel = "gemma4:12b"
        $embedModel = "bge-m3:latest"
        $ctxLen = 32768
        $maxLoaded = 2
        $voiceModel = "gemma4-voice:e4b"
        $sageFlag = if ($useSage) { "--use-sage-attention " } else { "" }
        $comfyFlags = "--listen 0.0.0.0 --port 8188 --reserve-vram 0.4 ${sageFlag}--preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
        if ($RamGiB -ge 32) {
            $pipelines = @("z-image", "chroma", "qwen-edit", "wan-video")
            $recModules = @("core", "rag", "search", "heavy-llm", "voice", "media", "sandbox")
        } else {
            $pipelines = @("z-image", "chroma")
            $recModules = @("core", "rag", "search", "voice", "media")
            $blocked["heavy-llm"] = "qwen4-35b-a3b requires 32 GB+ system RAM."
        }
    } else {
        $tier = "T5"
        $chatModel = "gemma4:26b"
        $embedModel = "bge-m3:latest"
        $ctxLen = 32768
        $maxLoaded = 2
        $voiceModel = "gemma4-voice:e4b"
        $sageFlag = if ($useSage) { "--use-sage-attention " } else { "" }
        $comfyFlags = "--listen 0.0.0.0 --port 8188 --reserve-vram 0.4 ${sageFlag}--preview-method none --disable-auto-launch --disable-partner-nodes --disable-metadata"
        $pipelines = if ($RamGiB -ge 32) { @("z-image", "chroma", "qwen-edit", "wan-video") } else { @("z-image", "chroma", "qwen-edit") }
        $recModules = @("core", "rag", "search", "heavy-llm", "voice", "media", "sandbox")
    }

    # Apply <16 GB system RAM guard across ALL GPU tiers so 8 GB RAM hosts aren't starved
    if ($RamGiB -lt 16) {
        $blocked["rag"] = "Less than 16 GB system RAM; Docling + reranker may starve the host."
        $blocked["voice"] = "Less than 16 GB system RAM; CPU Whisper + Piper adds ~2.4 GiB."
        $blocked["sandbox"] = "Less than 16 GB system RAM."
        $blocked["heavy-llm"] = "Less than 16 GB system RAM."
        $blocked["media"] = "Less than 16 GB system RAM; ComfyUI weight staging risks OOM."
        $pipelines = @()
        $recModules = @("core", "search")
    }

    return @{
        tier                         = $tier
        effective_vram_mib           = $effectiveVram
        recommended_modules          = $recModules
        blocked_modules              = $blocked
        recommended_comfyui_pipelines = $pipelines
        ollama_chat_model            = $chatModel
        ollama_embed_model           = $embedModel
        ollama_context_length        = $ctxLen
        ollama_max_loaded_models     = $maxLoaded
        voice_model_id               = $voiceModel
        comfyui_flags                = $comfyFlags
        wsl_memory_gb                = $wslMemGb
        low_ram_mode                 = $lowRam
        threads                      = $threads
        pytorch_cuda_index           = $cudaIndex
        use_sage_attention           = $useSage
    }
}

# --- Live host probing (WMI/CIM calls guarded for sandboxed shells) ---
$os = try { Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { $null }
$cpu = try { Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1 } catch { $null }
$cs = try { Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { $null }
$wmiAvailable = ($null -ne $cpu -or $null -ne $cs)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$totalRamGiB = 0
$freeRamGiB = 0.0
if ($cs -and $cs.TotalPhysicalMemory) {
    $totalRamGiB = [int][math]::Round($cs.TotalPhysicalMemory / 1GB)
    $freeRamGiB = if ($os -and $os.FreePhysicalMemory) { [math]::Round($os.FreePhysicalMemory / 1MB, 1) } else { 0.0 }
} else {
    try {
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
        $totalRamGiB = [int][math]::Round($ci.TotalPhysicalMemory / 1GB)
        $freeRamGiB = [math]::Round($ci.AvailablePhysicalMemory / 1GB, 1)
    } catch {
        $totalRamGiB = 16
    }
}
$physCores = if ($cpu -and $cpu.NumberOfCores) { [int]$cpu.NumberOfCores } else { [int][math]::Max(2, [Environment]::ProcessorCount / 2) }
$logCores = if ($cpu -and $cpu.NumberOfLogicalProcessors) { [int]$cpu.NumberOfLogicalProcessors } else { [Environment]::ProcessorCount }

# Video controllers & NVIDIA probe (with fallback to standard NVSMI path if not on PATH)
$controllers = @(try { Get-CimInstance Win32_VideoController -ErrorAction Stop | Select-Object -ExpandProperty Name } catch { @() })
$hasIGpu = [bool]($controllers | Where-Object { $_ -match '(?i)Intel|AMD Radeon.*Graphics' })
$nvidiaInfo = @{
    present        = $false
    name           = ""
    vram_total_mib = 0
    vram_used_mib  = 0
    vram_free_mib  = 0
    driver_version = ""
    compute_cap    = 0.0
    cuda_version   = 0.0
}

$nvidiaSmiCmd = $null
$smiLookup = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if ($smiLookup) {
    $nvidiaSmiCmd = $smiLookup.Source
} else {
    $stdSmi = Join-Path $env:ProgramFiles "NVIDIA Corporation\NVSMI\nvidia-smi.exe"
    if (Test-Path -LiteralPath $stdSmi) { $nvidiaSmiCmd = $stdSmi }
}

if ($nvidiaSmiCmd) {
    $smiCsv = (& $nvidiaSmiCmd --query-gpu=name,memory.total,memory.used,memory.free,driver_version,compute_cap --format=csv,noheader,nounits 2>$null) | Select-Object -First 1
    if ($smiCsv -and ($smiCsv -split ',').Count -ge 6) {
        $parts = $smiCsv -split ','
        $nvidiaInfo.present = $true
        $nvidiaInfo.name = $parts[0].Trim()
        $nvidiaInfo.vram_total_mib = Try-ParseInt $parts[1] 0
        $nvidiaInfo.vram_used_mib = Try-ParseInt $parts[2] 0
        $nvidiaInfo.vram_free_mib = Try-ParseInt $parts[3] 0
        $nvidiaInfo.driver_version = $parts[4].Trim()
        $nvidiaInfo.compute_cap = Try-ParseDouble $parts[5] 0.0
    }
    $smiHeader = (& $nvidiaSmiCmd 2>&1) -join "`n"
    if ($smiHeader -match 'CUDA(?:\s+UMD)?\s+Version:\s*(\d+\.\d+)') {
        $nvidiaInfo.cuda_version = Try-ParseDouble $Matches[1] 0.0
    }
}
$nonNvidiaGpuDetected = (-not $nvidiaInfo.present) -and ($controllers.Count -gt 0)

# Drives (pure .NET DriveInfo — works without WMI/CIM in sandboxed terminals)
$drives = @(
    [System.IO.DriveInfo]::GetDrives() |
        Where-Object { $_.DriveType -eq [System.IO.DriveType]::Fixed -and $_.IsReady } |
        ForEach-Object {
            @{
                drive   = $_.Name.TrimEnd('\')
                free_gb = [math]::Round($_.AvailableFreeSpace / 1GB, 1)
                size_gb = [math]::Round($_.TotalSize / 1GB, 1)
            }
        }
)
$cDrive = $drives | Where-Object { $_.drive -ieq "C:" } | Select-Object -First 1
$largestDrive = $drives | Sort-Object { $_.free_gb } -Descending | Select-Object -First 1

# Existing .wslconfig (guarded for sandboxed shells that block access outside workspace)
$wslCfgPath = Join-Path $env:USERPROFILE ".wslconfig"
$wslCfgExists = $false
$wslCfgMem = ""
try {
    $wslCfgExists = Test-Path -LiteralPath $wslCfgPath -ErrorAction Stop
    if ($wslCfgExists) {
        $rawWsl = Get-Content -LiteralPath $wslCfgPath -Raw -ErrorAction SilentlyContinue
        if ($rawWsl -match '(?im)^\s*memory\s*=\s*([^\r\n#]+)') {
            $wslCfgMem = $Matches[1].Trim()
        }
    }
} catch {
    $wslCfgExists = $false
}

# Tools
function Get-ToolStatus([string]$Cmd, [string[]]$VerArgs) {
    $found = Get-Command $Cmd -ErrorAction SilentlyContinue
    if (-not $found) { return @{ installed = $false; version = "" } }
    try {
        $out = (& $Cmd @VerArgs 2>&1 | Select-Object -First 1) -as [string]
        return @{ installed = $true; version = if ($out) { ($out -replace "`0", "").Trim() } else { "installed" } }
    } catch {
        return @{ installed = $true; version = "installed (exec restricted)" }
    }
}

$tools = @{
    winget = Get-ToolStatus "winget" @("--version")
    git    = Get-ToolStatus "git" @("--version")
    docker = Get-ToolStatus "docker" @("--version")
    wsl    = Get-ToolStatus "wsl" @("--version")
    ollama = Get-ToolStatus "ollama" @("--version")
    uv     = Get-ToolStatus "uv" @("--version")
    curl   = Get-ToolStatus "curl.exe" @("--version")
}

$wslEnabled = $false
if ($tools.wsl.installed) {
    & wsl --status *> $null
    $wslEnabled = ($LASTEXITCODE -eq 0)
}
$tools.wsl["wsl_enabled"] = $wslEnabled

$ollamaModels = @()
if ($tools.ollama.installed) {
    $olOut = @(& ollama list 2>$null | Select-Object -Skip 1)
    foreach ($line in $olOut) {
        $tok = ($line -split '\s+')[0]
        if ($tok) { $ollamaModels += $tok }
    }
}

$runningWsl = @()
if ($tools.wsl.installed) {
    $rawRunningWsl = @(& wsl --list --running --quiet 2>$null)
    if ($LASTEXITCODE -eq 0) {
        $runningWsl = @(
            $rawRunningWsl |
                ForEach-Object { ($_ -replace "`0", "").Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
    }
}

# Occupied ports (pure .NET IPGlobalProperties works without WMI/CIM; enrich process name if CIM available)
$occupiedPorts = @{}
$activeListeners = @(try { [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() } catch { @() })
foreach ($p in @(3000, 8085, 8188, 11434)) {
    $hit = $activeListeners | Where-Object { $_.Port -eq $p } | Select-Object -First 1
    if ($hit) {
        $label = "listening"
        try {
            $conn = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction Stop | Select-Object -First 1
            if ($conn) {
                $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
                $label = if ($proc) { $proc.ProcessName } else { "PID:$($conn.OwningProcess)" }
            }
        } catch {}
        $occupiedPorts["$p"] = $label
    }
}

# Physical LAN detection (CIM default route first, pure .NET NetworkInterface fallback for sandboxed shells)
$lanInfo = @{
    interface        = ""
    ip               = ""
    prefix_length    = 24
    subnet_cidr      = ""
    network_category = ""
    dhcp_enabled     = $true
    defender_fw_on   = $true
}
$defRoute = try {
    Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
        Where-Object { $_.InterfaceAlias -notmatch '(?i)vEthernet|Tailscale|WireGuard|Loopback|ZeroTier|VPN|TAP|TUN' } |
        Sort-Object RouteMetric, InterfaceMetric |
        Select-Object -First 1
} catch { $null }
if ($defRoute) {
    $ipObj = try {
        Get-NetIPAddress -InterfaceIndex $defRoute.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' } |
            Select-Object -First 1
    } catch { $null }
    if ($ipObj) {
        $lanInfo.interface = $ipObj.InterfaceAlias
        $lanInfo.ip = $ipObj.IPAddress
        $lanInfo.prefix_length = [int]$ipObj.PrefixLength
        $ipBytes = ([System.Net.IPAddress]::Parse($ipObj.IPAddress)).GetAddressBytes()
        $maskInt = [uint32]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $ipObj.PrefixLength))
        $maskBytes = [System.BitConverter]::GetBytes($maskInt)
        [Array]::Reverse($maskBytes)
        $netBytes = for ($i = 0; $i -lt 4; $i++) { $ipBytes[$i] -band $maskBytes[$i] }
        $lanInfo.subnet_cidr = "$(($netBytes -join '.'))/$($ipObj.PrefixLength)"
        $lanInfo.dhcp_enabled = ($ipObj.PrefixOrigin -eq 'Dhcp')
    }
    $prof = try { Get-NetConnectionProfile -InterfaceIndex $defRoute.InterfaceIndex -ErrorAction Stop | Select-Object -First 1 } catch { $null }
    if ($prof) { $lanInfo.network_category = [string]$prof.NetworkCategory }
}
if ([string]::IsNullOrWhiteSpace($lanInfo.ip)) {
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {
            $_.OperationalStatus -eq [System.Net.NetworkInformation.OperationalStatus]::Up -and
            $_.NetworkInterfaceType -in @([System.Net.NetworkInformation.NetworkInterfaceType]::Ethernet, [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211) -and
            $_.Name -notmatch '(?i)vEthernet|Tailscale|WireGuard|Loopback|ZeroTier|VPN|TAP|TUN'
        }
        foreach ($nic in $nics) {
            $ipProps = $nic.GetIPProperties()
            if ($ipProps.GatewayAddresses.Count -eq 0) { continue }
            $uni = $ipProps.UnicastAddresses | Where-Object {
                $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
                $_.Address.ToString() -notlike '169.254.*' -and $_.Address.ToString() -ne '127.0.0.1'
            } | Select-Object -First 1
            if ($uni) {
                $lanInfo.interface = $nic.Name
                $lanInfo.ip = $uni.Address.ToString()
                $lanInfo.prefix_length = [int]$uni.PrefixLength
                $ipBytes = $uni.Address.GetAddressBytes()
                $maskInt = [uint32]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $uni.PrefixLength))
                $maskBytes = [System.BitConverter]::GetBytes($maskInt)
                [Array]::Reverse($maskBytes)
                $netBytes = for ($i = 0; $i -lt 4; $i++) { $ipBytes[$i] -band $maskBytes[$i] }
                $lanInfo.subnet_cidr = "$(($netBytes -join '.'))/$($uni.PrefixLength)"
                break
            }
        }
    } catch {}
}
$fwProfiles = @(try { Get-NetFirewallProfile -ErrorAction Stop } catch { @() })
if ($fwProfiles.Count -gt 0) {
    $lanInfo.defender_fw_on = [bool]($fwProfiles | Where-Object { $_.Name -eq 'Private' -and $_.Enabled })
}

$recommendation = Get-RecommendedTier `
    -VramMiB $nvidiaInfo.vram_total_mib `
    -UsedVramMiB $nvidiaInfo.vram_used_mib `
    -RamGiB $totalRamGiB `
    -HasIGpu $hasIGpu `
    -ComputeCap $nvidiaInfo.compute_cap `
    -HasNvidia $nvidiaInfo.present `
    -CudaVersion $nvidiaInfo.cuda_version `
    -PhysicalCores $physCores

$report = [ordered]@{
    os = @{
        caption          = if ($os) { $os.Caption } else { "Windows" }
        build            = if ($os) { $os.BuildNumber } else { "" }
        ps_version       = $PSVersionTable.PSVersion.ToString()
        is_admin         = $isAdmin
        execution_policy = [string](Get-ExecutionPolicy)
    }
    cpu = @{
        name                   = if ($cpu) { $cpu.Name.Trim() } else { "" }
        physical_cores         = $physCores
        logical_cores          = $logCores
        wmi_available          = $wmiAvailable
        virtualization_enabled = if ($cpu) { [bool]$cpu.VirtualizationFirmwareEnabled } else { $false }
        hypervisor_present     = if ($cs) { [bool]$cs.HypervisorPresent } else { $false }
    }
    ram = @{
        total_gib          = $totalRamGiB
        free_gib           = $freeRamGiB
        wslconfig_exists   = $wslCfgExists
        wslconfig_memory   = $wslCfgMem
    }
    gpu = @{
        controllers             = $controllers
        has_igpu                = $hasIGpu
        non_nvidia_gpu_detected = $nonNvidiaGpuDetected
        high_vram_in_use        = ($nvidiaInfo.present -and $nvidiaInfo.vram_used_mib -gt 2000)
        nvidia                  = $nvidiaInfo
    }
    storage = @{
        drives        = $drives
        c_free_gb     = if ($cDrive) { $cDrive.free_gb } else { 0.0 }
        largest_drive = if ($largestDrive) { $largestDrive.drive } else { "C:" }
    }
    tools          = $tools
    ollama_models_env = [string]([Environment]::GetEnvironmentVariable("OLLAMA_MODELS", "User"))
    existing_ollama_models = $ollamaModels
    running_wsl_distros    = $runningWsl
    occupied_ports = $occupiedPorts
    network        = $lanInfo
    recommendation = $recommendation
}

$jsonPayload = ($report | ConvertTo-Json -Depth 6)
if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
    $parent = Split-Path -Parent $OutFile
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($OutFile, ($jsonPayload -replace "`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
}

if ($Json) {
    $jsonPayload
} else {
    Write-Host "=== Hardware & Environment Probe ===" -ForegroundColor Cyan
    Write-Host "OS:      $($report.os.caption) (Build $($report.os.build), Admin=$($report.os.is_admin))"
    Write-Host "CPU:     $($report.cpu.name) ($physCores cores / $logCores threads, VT-x=$($report.cpu.virtualization_enabled), Hypervisor=$($report.cpu.hypervisor_present))"
    Write-Host "RAM:     ${totalRamGiB} GiB total (${freeRamGiB} GiB free, .wslconfig memory='$wslCfgMem')"
    if ($nvidiaInfo.present) {
        Write-Host "GPU:     $($nvidiaInfo.name) ($($nvidiaInfo.vram_total_mib) MiB VRAM, CC $($nvidiaInfo.compute_cap), CUDA $($nvidiaInfo.cuda_version), iGPU=$hasIGpu)"
    } else {
        Write-Host "GPU:     No NVIDIA CUDA GPU detected ($($controllers -join '; '))" -ForegroundColor Yellow
    }
    Write-Host "Storage: C: free $($report.storage.c_free_gb) GB | Recommended drive: $($report.storage.largest_drive)"
    Write-Host "LAN:     $($lanInfo.ip) ($($lanInfo.subnet_cidr), Profile=$($lanInfo.network_category), DHCP=$($lanInfo.dhcp_enabled))"
    Write-Host "Tier:    $($recommendation.tier) (Effective VRAM: $($recommendation.effective_vram_mib) MiB, Modules: $($recommendation.recommended_modules -join ', '))" -ForegroundColor Green
}
